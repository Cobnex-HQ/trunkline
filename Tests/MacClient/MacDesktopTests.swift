import XCTest
import os
import CryptoKit
import AppKit
import Network
import VideoToolbox
import TrunklineCore
@testable import TrunklineHost

@MainActor
final class MacDesktopTests: XCTestCase {
    func testDatagramSealingPreservesPayloadAcrossBoundaries() throws {
        let key = SymmetricKey(size: .bits256)
        for size in [1, 384, 1159, 1160, 1161, 2320, 2321, 131072] {
            let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
            let packet = Data([0, 0, 0, 0]) + payload
            let count = (size + 1159) / 1160
            var datagrams = [Data]()
            try MediaDatagrams.seal(packet, sequence: 0x0102030405060708, key: key) { data, last in
                datagrams.append(data)
                XCTAssertEqual(last, datagrams.count == count)
                XCTAssertLessThanOrEqual(data.count, 1200)
            }
            XCTAssertEqual(datagrams.count, count)
            var restored = Data()
            for (index, data) in datagrams.enumerated() {
                let box = try AES.GCM.SealedBox(combined: data)
                let part = try AES.GCM.open(box, using: key)
                XCTAssertEqual(Array(part.prefix(12)), [1,2,3,4,5,6,7,8,0,UInt8(index),0,UInt8(count)])
                restored.append(part.dropFirst(12))
            }
            XCTAssertEqual(restored, payload)
        }
    }

    func testKotlinUDPPlayback() async throws {
        guard let path = ProcessInfo.processInfo.environment["TRUNKLINE_UDP_FIXTURE"] else {
            throw XCTSkip("Run Scripts/Checks/test-udp-playback.sh for Kotlin interoperability")
        }
        let directory = URL(fileURLWithPath: path)
        func read(_ file: String) async throws -> String {
            let url = directory.appendingPathComponent(file)
            for _ in 0..<200 {
                if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty { return text }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw PeerError.timeout
        }
        enum PeerError: Error { case timeout }
        let peer = try await read("peer").split(separator: " ")
        XCTAssertEqual(peer.count, 2)
        let id = try XCTUnwrap(UUID(uuidString: String(peer[0])))
        let port = try XCTUnwrap(UInt16(peer[1]))
        let lane = MediaDatagrams(host: "127.0.0.1", port: try XCTUnwrap(.init(rawValue: port)), id: id)
        defer { lane.stop() }
        try lane.keyData.base64EncodedData().write(to: directory.appendingPathComponent("key"), options: .atomic)
        lane.start()
        let proof = try await read("challenge")
        let token = try XCTUnwrap(UUID(uuidString: proof))
        lane.confirm(UUID(), token)
        lane.confirm(id, UUID())
        XCTAssertFalse(lane.active)
        lane.confirm(id, token)
        XCTAssertTrue(lane.active)
        let bytes = Data([0,0,11,184,101]) + Data(repeating: 11, count: 2999)
        let video = try EncodedMedia(.video(.init(bytes: bytes, sps: Data([103]), pps: Data([104]), width: 1280, height: 720)))
        let audio = try EncodedMedia(.opusAudio(Data([252,255,254])))
        for frame in 1...60 {
            lane.send(video, video: true)
            if frame % 6 != 0 { lane.send(audio, video: false) }
            try await Task.sleep(for: .milliseconds(16))
        }
        let result = try await read("done")
        XCTAssertEqual(result, "60 50")
        // Three unanswered probes plus the next one-second timer tick.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while lane.active, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(lane.active, "Missing probe replies must restore TLS")
    }

    func testBackpressureRequiresFreshReferenceAndLimitsRequests() {
        var gate = PortableVideoGate()
        XCTAssertEqual(gate.action(backlogged: true, key: false, now: 1), .request)
        XCTAssertEqual(gate.action(backlogged: true, key: true, now: 1.01), .drop)
        XCTAssertEqual(gate.action(backlogged: false, key: false, now: 1.1), .drop)
        XCTAssertEqual(gate.action(backlogged: false, key: false, now: 1.4), .request)
        XCTAssertEqual(gate.action(backlogged: false, key: true, now: 1.5), .send)
        XCTAssertEqual(gate.action(backlogged: false, key: false, now: 1.6), .send)
    }

    func testPortableOpusBuffersPartialAudioWithoutScreenCapture() {
        let packets = expectation(description: "Two Opus packets")
        packets.expectedFulfillmentCount = 2
        let stream = PortableStream(display: 0, audio: true, compressAudio: true) { message in
            guard case .opusAudio(let data) = message else { XCTFail("Expected compressed sound"); return }
            XCTAssertTrue((1...1275).contains(data.count))
            packets.fulfill()
        }
        let silence = [Float](repeating: 0, count: 1664)
        stream.sendAudio(left: silence, right: silence, stride: 1, frames: 256)
        stream.sendAudio(left: silence, right: silence, stride: 1, frames: 1664)
        wait(for: [packets], timeout: 1)
    }

    func testOpusPacketsAreIndependentOfCaptureBoundaries() {
        let left = (0..<4800).map { Float($0 % 97) / 97 - 0.5 }
        let right = (0..<4800).map { Float($0 % 53) / 53 - 0.5 }
        func encode(_ chunks: [Int]) -> [Data] {
            let packets = OSAllocatedUnfairLock(initialState: [Data]())
            let stream = PortableStream(display: 0, audio: true, compressAudio: true) { message in
                guard case .opusAudio(let packet) = message else { return XCTFail("Expected Opus") }
                packets.withLock { $0.append(packet) }
            }
            left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    var offset = 0
                    for count in chunks {
                        stream.sendAudio(left: l.baseAddress! + offset, right: r.baseAddress! + offset,
                                         stride: 1, frames: count)
                        offset += count
                    }
                }
            }
            return packets.withLock { $0 }
        }
        let aligned = encode(Array(repeating: 960, count: 5))
        XCTAssertEqual(aligned.count, 5)
        XCTAssertNotEqual(aligned.first, aligned.last)
        XCTAssertEqual(encode([256, 4096, 448]), aligned)
        XCTAssertEqual(encode([959, 1, 1, 959, 2880]), aligned)
    }

    func testPortableAudioPreservesStereoAndClipsInvalidSamples() {
        let packets = expectation(description: "Planar and interleaved PCM")
        packets.expectedFulfillmentCount = 2
        let expected: [Int16] = [32767, -32767, 0, 0, 16383, -16383]
        let stream = PortableStream(display: 0, audio: true) { message in
            guard case .audio(let packet) = message else { return XCTFail("Expected PCM") }
            XCTAssertEqual(packet.frameCount, 3)
            XCTAssertEqual(packet.samples, expected.withUnsafeBytes { Data($0) })
            packets.fulfill()
        }
        stream.sendAudio(left: [2, .nan, 0.5], right: [-2, .infinity, -0.5], stride: 1, frames: 3)
        let stereo: [Float] = [2, -2, .nan, .infinity, 0.5, -0.5]
        stereo.withUnsafeBufferPointer { ptr in
            stream.sendAudio(left: ptr.baseAddress!, right: ptr.baseAddress! + 1, stride: 2, frames: 3)
        }
        wait(for: [packets], timeout: 1)
    }

    func testCompressedVideoBytesSurviveSourceReleaseAndFragmentation() throws {
        func extract(_ chunks: [Data]) throws -> Data {
            var storage: CMBlockBuffer?
            XCTAssertEqual(CMBlockBufferCreateEmpty(allocator: nil, capacity: 2, flags: 0,
                                                    blockBufferOut: &storage), noErr)
            let block = try XCTUnwrap(storage)
            for data in chunks {
                let offset = block.dataLength
                XCTAssertEqual(CMBlockBufferAppendMemoryBlock(block, memoryBlock: nil, length: data.count,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                    dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag), noErr)
                let status = data.withUnsafeBytes {
                    CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                  offsetIntoDestination: offset, dataLength: data.count)
                }
                XCTAssertEqual(status, noErr)
            }
            return try XCTUnwrap(PortableStream.encodedBytes(block))
        }
        let head = Data(repeating: 9, count: 1024)
        let tail = Data(repeating: 7, count: 4096)
        let contiguous = try extract([head + tail])
        let fragmented = try extract([head, tail])
        XCTAssertEqual(contiguous, head + tail)
        XCTAssertEqual(fragmented, contiguous)
    }

    func testDamageAndMotionHysteresis() {
        XCTAssertNil(PortableDamage.coverage(nil, width: 100, height: 100))
        XCTAssertEqual(PortableDamage.coverage([], width: 100, height: 100), 0)
        let caret = NSValue(rect: CGRect(x: 98, y: 0, width: 20, height: 10))
        XCTAssertEqual(PortableDamage.coverage([caret], width: 100, height: 100), 0.002)
        var state = PortableDamage()
        for step in 0...20 {
            XCTAssertFalse(state.moving(0.01, now: Double(step) / 20))
        }
        XCTAssertFalse(state.moving(1, now: 2))
        XCTAssertFalse(state.moving(1, now: 3))
        for step in 1...14 { _ = state.moving(0.6, now: 3 + Double(step) / 20) }
        XCTAssertTrue(state.moving(0.6, now: 3.75))
        state.reset(at: 4)
        XCTAssertFalse(state.moving(1, now: 5))
    }

    func testMotionEncoderReturnsToSharpStaticKeyframe() async throws {
        let receivedSmall = OSAllocatedUnfairLock(initialState: false)
        let small = expectation(description: "Reduced IDR")
        let restored = expectation(description: "Static full-size IDR")
        let stream = PortableStream(display: 0, audio: false) { message in
            guard case .video(let frame) = message, frame.isKeyframe else { return }
            if frame.width == 240 && frame.height == 180 {
                receivedSmall.withLock { $0 = true }
                small.fulfill()
            }
            if frame.width == 320 && frame.height == 240 && receivedSmall.withLock({ $0 }) { restored.fulfill() }
        }
        defer { stream.stop() }
        try await stream.prepare(width: 320, height: 240, profile: .responsive)
        var pixel: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, options, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        stream.queue.sync {
            for i in 0...16 {
                stream.submitDesktop(buffer, coverage: 1, now: Double(i) / 20,
                    timestamp: CMTime(value: Int64(i), timescale: 20), duration: CMTime(value: 1, timescale: 20))
            }
            stream.flush()
        }
        await fulfillment(of: [small, restored], timeout: 5, enforceOrder: true)
    }

    func testAndroidEncoderProducesAVCCKeyframeWithoutScreenCapture() async throws {
        try await checkPortableKeyframe(hevc: false)
    }
    func testHEVCNegotiationProvidesUsableKeyframeOrH264Fallback() async throws {
        try await checkPortableKeyframe(hevc: true)
    }
    private func checkPortableKeyframe(hevc: Bool) async throws {
        let ready = expectation(description: "Android keyframe")
        let stream = PortableStream(display: 0, audio: false, hevc: hevc) { message in
            guard case .video(let frame) = message else { return }
            XCTAssertEqual(frame.width, 320)
            XCTAssertEqual(frame.height, 240)
            XCTAssertTrue(frame.isKeyframe)
            if let vps = frame.vps {
                XCTAssertTrue(hevc)
                XCTAssertEqual(vps.first.map { ($0 >> 1) & 63 }, 32)
                XCTAssertEqual(frame.sps.first.map { ($0 >> 1) & 63 }, 33)
                XCTAssertEqual(frame.pps.first.map { ($0 >> 1) & 63 }, 34)
                print("Portable codec HEVC")
            } else {
                XCTAssertEqual(frame.sps.first.map { $0 & 31 }, 7)
                XCTAssertEqual(frame.pps.first.map { $0 & 31 }, 8)
                print("Portable codec H264")
            }
            ready.fulfill()
        }
        defer { stream.stop() }
        try await stream.prepare(width: 320, height: 240, profile: .balanced)
        var pixel: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, options, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        for i in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, i), 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, i)*CVPixelBufferGetHeightOfPlane(buffer, i))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        stream.encode(buffer, timestamp: .zero, duration: CMTime(value: 1, timescale: 60))
        stream.flush()
        await fulfillment(of: [ready], timeout: 5)
    }

    #if DEBUG
    func testDeviceRefreshCountdown() throws {
        let state = try JSONDecoder().decode(RefreshState.self, from: Data(#"{"devices":{"id":{"kind":"iPad","status":"Installed and signed","expires":90000}}}"#.utf8))
        let record = try XCTUnwrap(state.devices["id"])
        XCTAssertEqual(record.countdown(at: Date(timeIntervalSince1970: 0)), "1d 1h left")
        XCTAssertEqual(record.countdown(at: Date(timeIntervalSince1970: 89990)), "1h left")
        XCTAssertEqual(record.countdown(at: Date(timeIntervalSince1970: 90000)), "Expired")
        XCTAssertEqual(RefreshState.Record(kind: "iPad", expires: nil, status: "").countdown(at: .now), "Awaiting first install")
    }
    #endif

    func testTabletControlValidatesAndDeduplicatesBeforeCreatingDisplay() async {
        let controls = MacControls()
        let invalid = MacControlRequest(action: .tabletDesktop(.init(width: 0, height: 1234)))
        let rejected = await controls.perform(invalid, createTabletDesktop: { _ in XCTFail("Invalid size reached the provider") })
        XCTAssertNotNil(rejected.error)
        let size = TabletDesktop(width: 2316, height: 1512)
        let request = MacControlRequest(action: .tabletDesktop(size))
        let accepted = await controls.perform(request, createTabletDesktop: { received in XCTAssertEqual(received, size) })
        XCTAssertNil(accepted.error)
        let replay = await controls.perform(request, createTabletDesktop: { _ in XCTFail("Duplicate display") })
        XCTAssertEqual(accepted, replay)
    }

    func testAwayPairingRepairsAnIncompleteDirectoryAndPreservesACompletePair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("Remote")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([8]).write(to: directory.appendingPathComponent("mac.json"))
        let savedMac = directory.appendingPathComponent("mac.json")
        let savedPhone = directory.appendingPathComponent("phone.json")
        let mac = Data(#"{"key":[1],"expected":"phone"}"#.utf8)
        let phone = Data(#"{"key":[2],"expected":"mac"}"#.utf8)
        try await AwayAccessHost.ensurePairing(in: directory) { staging in
            XCTAssertNotEqual(staging, directory)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            try mac.write(to: staging.appendingPathComponent("mac.json"))
            try phone.write(to: staging.appendingPathComponent("phone.json"))
        }
        XCTAssertEqual(try Data(contentsOf: savedMac), mac)
        XCTAssertEqual(try Data(contentsOf: savedPhone), phone)
        try await AwayAccessHost.ensurePairing(in: directory) { _ in XCTFail("A complete pair must be preserved") }
    }

    func testFailedAwayPairingLeavesTheExistingDirectoryIntact() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let savedMac = root.appendingPathComponent("mac.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([8]).write(to: savedMac)
        do {
            try await AwayAccessHost.ensurePairing(in: root) { staging in
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            }
            XCTFail("Expected incomplete generation to fail")
        } catch {
            XCTAssertEqual(try Data(contentsOf: savedMac), Data([8]))
        }
    }

    func testStopInvalidatesADesktopRestartWaitingForShutdown() async throws {
        let suite = "desktop-restart-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let waiting = expectation(description: "Restart is waiting for the old desktop to stop")
        var finish: CheckedContinuation<Void, Never>?
        let desktop = DesktopHost(defaults: defaults, finishProcesses: { _ in
            guard finish == nil else { return }
            await withCheckedContinuation { finish = $0; waiting.fulfill() }
        })
        desktop.setEnabled(false)
        let restart = Task { await desktop.restart() }
        await fulfillment(of: [waiting], timeout: 2)
        desktop.stop()
        finish?.resume()
        await restart.value
        XCTAssertFalse(desktop.desktopEnabled)
        XCTAssertFalse(desktop.running)
        XCTAssertEqual(desktop.status, "Desktop is off")
    }

    func testDesktopStartupPreservesExplicitlyDisabledPreference() async throws {
        let suite = "desktop-disabled-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(DesktopHost(defaults: defaults).desktopEnabled)
        DesktopHost(defaults: defaults).setEnabled(false)
        let reopened = DesktopHost(defaults: defaults)
        await reopened.start()
        XCTAssertFalse(reopened.desktopEnabled)
        XCTAssertFalse(reopened.starting)
        XCTAssertEqual(reopened.status, "Desktop is off")
    }

    func testConnectionHealthControlHasAVisibleSize() throws {
        let controller = MacDesktopWindow(engine: RecordingMacEngine(), name: "Fixture", size: .init(width: 1280, height: 720))
        controller.configureHealth {
            ConnectionHealth(now: 10, roundTripMS: 25, roundTripTime: 10, frameLoss: 0.01, videoTime: 10, videoKbps: 12000, route: .away)
        }
        defer { controller.close() }
        let button = try XCTUnwrap(controller.window?.titlebarAccessoryViewControllers.first?.view as? NSButton)
        XCTAssertGreaterThan(button.frame.width, 40)
        XCTAssertGreaterThan(button.frame.height, 15)
        XCTAssertEqual(button.title, "Connection health")
    }

    func testMouseMapsToVideoAndReleasesOutsideThePicture() throws {
        let engine = RecordingMacEngine()
        let view = MacDesktopView(engine: engine, aspect: 2)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let local = CGPoint(x: 250, y: 275)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: view.convert(local, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        view.mouseDown(with: event)
        XCTAssertEqual(engine.position?.x ?? -1, 0.25, accuracy: 0.001)
        XCTAssertEqual(engine.position?.y ?? -1, 0.25, accuracy: 0.001)
        XCTAssertEqual(engine.buttons.last?.0, 1)
        XCTAssertEqual(engine.buttons.last?.1, true)
        let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: -100, y: -100), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        view.mouseUp(with: outside)
        XCTAssertEqual(engine.buttons.last?.1, false)
    }
    func testLosingFocusReleasesHeldKeysAndButtons() throws {
        let engine = RecordingMacEngine()
        let view = MacDesktopView(engine: engine, aspect: 1)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        view.keyDown(with: event)
        XCTAssertEqual(engine.keys.last?.0, 0x41)
        XCTAssertEqual(engine.keys.last?.1, true)
        view.releaseInput()
        XCTAssertEqual(engine.keys.last?.1, false)
        let count = engine.keys.count
        view.releaseInput()
        XCTAssertEqual(engine.keys.count, count)
    }
}

private final class RecordingMacEngine: MacDesktopEngine {
    var position: CGPoint?
    var buttons: [(Int32, Bool)] = []
    var keys: [(UInt16, Bool)] = []
    override func moveX(_ x: Double, y: Double) { position = CGPoint(x: x, y: y) }
    override func button(_ button: Int32, down: Bool) { buttons.append((button, down)) }
    override func key(_ key: UInt16, down: Bool, modifiers: UInt8) { keys.append((key, down)) }
}
