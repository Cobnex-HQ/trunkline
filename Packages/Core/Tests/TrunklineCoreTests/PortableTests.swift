import XCTest
@testable import TrunklineCore

final class PortableTests: XCTestCase {
    func testKotlinFrames() throws {
        let json = #"{"desktopImage":{"_0":"AQID"}}"#
        var parser = PacketParser()
        let messages = try parser.append(Data([0, 0, 0, UInt8(json.utf8.count + 1), 0]) + Data(json.utf8))
        guard case let .desktopImage(data) = messages.first else { return XCTFail() }
        XCTAssertEqual(data, Data([1, 2, 3]))
        XCTAssertEqual(String(decoding: try PacketCodec.encode(.requestDesktopImage).dropFirst(5), as: UTF8.self),
                       #"{"requestDesktopImage":{}}"#)
        XCTAssertTrue(WireMessage.desktopClick(x: 0, y: 1).isValidInput)
        XCTAssertFalse(WireMessage.desktopClick(x: .nan, y: 1).isValidInput)
        XCTAssertFalse(WireMessage.desktopClick(x: 1.1, y: 1).isValidInput)
    }

    @MainActor
    func testKotlinHost() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["TRUNKLINE_TEST_FIXTURE"] else {
            throw XCTSkip("Run the JVM loopback fixture to test Swift and Kotlin together.")
        }
        let lines = try String(contentsOfFile: fixture, encoding: .utf8).components(separatedBy: "\n")
        let details = try PairingDetails.parse(lines[0])
        guard details.host == "127.0.0.1", lines.count >= 2 else { return XCTFail() }
        let channel = SecureChannel(pairing: details)
        let received = expectation(description: "Received JPEG and round-tripped a file via Kotlin")
        let payload = Data([0, 1, 2, 255, 254])
        let filename = UUID().uuidString + ".bin"
        channel.onReady = { channel.send(.authenticate(passcode: lines[1], device: DeviceClaim(name: "Test"))) }
        channel.onMessage = { message in
            switch message {
            case let .accepted(_, display, flags):
                XCTAssertEqual(display.width, 240)
                XCTAssertTrue(flags?.contains("portableOnly") == true)
                channel.send(.requestDesktopImage)
            case let .desktopImage(bytes):
                XCTAssertEqual(bytes.prefix(2), Data([255, 216]))
                channel.send(.beginUpload(name: filename, size: Int64(payload.count)))
            case let .uploadReady(id):
                channel.send(.uploadChunk(id: id, offset: 0, bytes: payload))
            case .uploadComplete:
                channel.send(.listFiles(path: ""))
            case let .fileList(_, entries):
                XCTAssertTrue(entries.contains { $0.name == filename })
                channel.send(.download(path: filename))
            case let .downloadStarted(id, name, size):
                XCTAssertEqual(name, filename)
                XCTAssertEqual(size, Int64(payload.count))
                channel.send(.requestChunk(id: id, offset: 0))
            case let .downloadChunk(_, offset, bytes, last):
                XCTAssertTrue(last)
                XCTAssertEqual(offset, 0)
                XCTAssertEqual(bytes, payload)
                received.fulfill()
            default: XCTFail("Unexpected reply")
            }
        }
        channel.start()
        await fulfillment(of: [received], timeout: 10)
        channel.onMessage = nil
        channel.close("Test complete")
    }
}
