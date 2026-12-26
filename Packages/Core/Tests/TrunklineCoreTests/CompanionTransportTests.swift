import XCTest
@testable import TrunklineCore

final class CompanionTransportTests: XCTestCase {
    func testMediaTicketIsBoundToCurrentOwnerAndExpires() {
        let owner = UUID(), token = UUID()
        let ticket = MediaTicket(owner: owner, token: token, now: 42)
        XCTAssertTrue(ticket.matches(owner: owner, token: token, now: 43))
        XCTAssertFalse(ticket.matches(owner: nil, token: token, now: 43))
        XCTAssertFalse(ticket.matches(owner: UUID(), token: token, now: 43))
        XCTAssertFalse(ticket.matches(owner: owner, token: UUID(), now: 43))
        XCTAssertFalse(ticket.matches(owner: owner, token: token, now: 52))
    }
    func testVideoLimitIncludesParameterSetsAndExcludesLengthPrefix() throws {
        for vps in [nil, Data([64])] {
            let overhead = vps == nil ? 11 : 14
            func message(_ size: Int) -> WireMessage {
                .video(.init(bytes: Data(repeating: 7, count: size), sps: Data([1]), pps: Data([2]),
                             width: 640, height: 480, vps: vps))
            }
            let limit = PacketCodec.maximumSize - overhead
            let encoded = try PacketCodec.encode(message(limit))
            XCTAssertEqual(encoded.count, PacketCodec.maximumSize + 4)
            XCTAssertEqual(Array(encoded.prefix(4)), [0, 64, 0, 0])
            XCTAssertThrowsError(try PacketCodec.encode(message(limit + 1)))
        }
    }
    func testHEVCFrameRoundTripAndTruncatedHeader() throws {
        let frame = VideoFrame(bytes: Data([0,0,0,2,38,1]), sps: Data([66]), pps: Data([68]),
                               width: 1280, height: 720, vps: Data([64]))
        XCTAssertTrue(frame.isKeyframe)
        let encoded = try PacketCodec.encode(.video(frame))
        XCTAssertEqual(Array(encoded.dropFirst(4).prefix(14)),[5,5,0,2,208,0,1,0,1,0,1,64,66,68])
        var parser = PacketParser()
        XCTAssertEqual(try parser.append(encoded), [.video(frame)])
        XCTAssertThrowsError(try PacketCodec.decode(Data(encoded.dropFirst(4).prefix(10))))
    }

    func testOpusFramingAndPermission() throws {
        let message = WireMessage.opusAudio(Data([1,2,3]))
        XCTAssertFalse(CompanionTransportPolicy.allows(message))
        XCTAssertEqual(try PacketCodec.decode(Data([4,3,192,1,2,3])), message)
        XCTAssertThrowsError(try PacketCodec.encode(.opusAudio(Data())))
        XCTAssertThrowsError(try PacketCodec.decode(Data([4,0,1,1])))
    }
    func testNativeAndroidStreamRequiresExplicitHostNegotiation() throws {
        let request = try JSONDecoder().decode(WireMessage.self, from: Data(#"{"openPortableStream":{"profile":"balanced","tablet":true,"audio":false}}"#.utf8))
        XCTAssertEqual(request, .openPortableStream(profile: .balanced, tablet: true, audio: false))
        XCTAssertFalse(CompanionTransportPolicy.allows(.pointer(x: 1,y: 0,phase: .down)))
        XCTAssertTrue(CompanionTransportPolicy.allows(.pointer(x: 1,y: 0,phase: .down), portable: true))
        XCTAssertFalse(CompanionTransportPolicy.allows(.key(code: 999, modifiers: 0), portable: true))
    }
    // Allowing legacy media or desktop input would reintroduce the custom streaming path.
    func testCompanionRejectsLegacyDesktopTraffic() {
        let messages: [WireMessage] = [
            .startStream(profile: .responsive), .stopStream, .requestKeyframe,
            .setAudioEnabled(true), .audio(AudioPacket(samples: Data(repeating: 0, count: 4), frameCount: 1)),
            .video(VideoFrame(bytes: Data([1]), sps: Data([1]), pps: Data([1]), width: 1, height: 1)),
            .pointer(x: 0.5, y: 0.5, phase: .down), .scroll(dx: 0, dy: 1),
            .text("hello"), .key(code: 36, modifiers: 0)
        ]
        for message in messages { XCTAssertFalse(CompanionTransportPolicy.allows(message), "\(message)") }
    }
    func testCompanionPreservesAuthenticationTerminalAndFileTraffic() {
        let id = UUID()
        let messages: [WireMessage] = [.authenticate(passcode: "passcode"), .accepted(name: "Mac", display: .init(width: 3024, height: 1964)),
            .ping, .pong, .listTerminals, .terminalInput(id: id, bytes: Data([3])),
            .terminalOutput(id: id, bytes: Data([27,91,65]), reset: false),
            .resizeTerminal(id: id, columns: 80, rows: 24), .listFiles(path: ""),
            .requestClipboard, .setClipboard("hello"), .operationError("unavailable")]
        for message in messages { XCTAssertTrue(CompanionTransportPolicy.allows(message), "\(message)") }
    }
}
