import AppKit
import Network
import ScreenCaptureKit

// Once a reference frame is discarded, resume only on a decodable IDR.
struct PortableVideoGate {
    enum Action { case send, request, drop }
    private var nextRequest: TimeInterval?

    mutating func action(backlogged: Bool, key: @autoclosure () -> Bool, now: TimeInterval) -> Action {
        if !backlogged && (nextRequest == nil || key()) {
            nextRequest = nil
            return .send
        }
        if let nextRequest, now < nextRequest { return .drop }
        nextRequest = now + 0.25
        return .request
    }
}

// ScreenCaptureKit reports damage in pixels. A small cursor or blinking caret
// should retain sharp text. Missing metadata always takes the full update path.
struct PortableDamage {
    private var since: Double?
    private var last = -Double.infinity
    private var cooldown = -Double.infinity

    static func coverage(_ rects: [NSValue]?, width: Int, height: Int) -> Double? {
        guard let rects, width > 0, height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var area = 0.0
        for value in rects {
            let rect = value.rectValue.intersection(bounds)
            if !rect.isEmpty { area += rect.width * rect.height }
        }
        // Overlap is conservative for motion detection. Never suppress a
        // nonempty list if its coordinate space differs from the output.
        if area == 0 && !rects.isEmpty { return nil }
        return min(1, area / (bounds.width * bounds.height))
    }

    mutating func moving(_ coverage: Double?, now: Double) -> Bool {
        guard now >= cooldown, let coverage, coverage >= 0.35 else { since = nil; return false }
        if now - last > 0.1 || since == nil { since = now }
        last = now
        return now - (since ?? now) >= 0.6
    }

    mutating func reset(at now: Double) {
        cooldown = now + 3
        since = nil
    }
}

@MainActor
final class PortableCapture {
    private var videoGate = PortableVideoGate()
    private var quality = AdaptiveStreamPolicy(maximumKbps: 8000)
    private var sampleStart = 0.0
    private var sent = 0
    private var blocked = 0

    private func observe(backlog: Bool, now: Double) {
        sent += 1
        if backlog { blocked += 1 }
        guard now - sampleStart >= 1 else { return }
        defer { sent = 0; blocked = 0; sampleStart = now }
        guard sent >= 8 else { return }
        if let kbps = quality.observe(loss: Double(blocked) / Double(sent), sampleTime: now, now: now) {
            live?.setBitrate(kbps)
        }
    }
    private var live: PortableStream?
    private(set) var datagrams: MediaDatagrams?
    func startDatagrams(host: NWEndpoint.Host, port: UInt16, id: UUID, channel: SecureChannel) {
        guard live != nil, let port = NWEndpoint.Port(rawValue: port) else { return }
        let lane = MediaDatagrams(host: host, port: port, id: id)
        datagrams = lane
        lane.onChange = { [weak self, weak lane] in
            guard let self, self.datagrams === lane else { return }
            self.requestKeyframe()
        }
        channel.send(.datagramKey(id: id, key: lane.keyData))
        lane.start()
    }
    private var start: Task<Void,Never>?
    private var drag: CGPoint?
    private var generation: UUID?
    func requestKeyframe() { live?.keyframe() }
    private var task: Task<Void, Never>?
    private var lastDisplay: CGDirectDisplayID?
    private var enabled: Bool {
        UserDefaults.standard.bool(forKey: "portablePreview") && CGPreflightScreenCaptureAccess()
    }
    private var input: Bool {
        UserDefaults.standard.bool(forKey: "portableClicks") && CGPreflightPostEventAccess()
    }
    var features: [String] {
        guard enabled else { return [] }
        var result = ["portableDesktopV1"]
        if input { result.append("portableClickV1") }
        if nativeEnabled {
            result += ["androidStreamV1","mediaChannelV1","opus20V1","fastFramesV1","udpMediaV1"]
            result.append("hevcV1")
            if fullInput { result.append("androidInputV1") }
            if soundAllowed { result.append("androidAudioV1") }
        }
        return result
    }
    func reset() {
        stopStream()
        task?.cancel()
        task = nil
        lastDisplay = nil
    }
    func request(reply: @escaping (Data?) -> Void) {
        guard enabled else { reply(nil); return }
        guard task == nil else { return }
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                try await Task.sleep(for: .milliseconds(100))
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let screen = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
                      !Task.isCancelled, enabled else { return reply(nil) }
                let config = SCStreamConfiguration()
                let scale = min(1, 1440 / Double(max(screen.width, screen.height)))
                config.width = max(1, Int(Double(screen.width) * scale))
                config.height = max(1, Int(Double(screen.height) * scale))
                config.showsCursor = true
                let filter = SCContentFilter(display: screen, excludingWindows: [])
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard !Task.isCancelled, enabled, screen.displayID == CGMainDisplayID(),
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.65]),
                      data.count < 2_900_000 else { return reply(nil) }
                lastDisplay = screen.displayID
                reply(data)
            } catch { if !Task.isCancelled { reply(nil) } }
        }
    }
    func click(x: Double, y: Double) {
        guard enabled, input, let display = lastDisplay, display == CGMainDisplayID(),
              (0...1).contains(x), (0...1).contains(y) else { return }
        let bounds = CGDisplayBounds(display)
        let point = CGPoint(x: bounds.minX + x * (bounds.width - 1), y: bounds.minY + y * (bounds.height - 1))
        for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
    }
}

import VideoToolbox
import AVFoundation
#if canImport(TrunklineCore)
import TrunklineCore
#endif

// Each stream owns its encoder and serial capture queue. Never forward samples
// from a previous attachment after the authenticated session has changed.
final class PortableStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "trunkline.android.capture", qos: .userInteractive)
    let display: CGDirectDisplayID
    let audio: Bool
    var capture: SCStream?
    private var encoder: VTCompressionSession?
    private var forceKey = true
    private var damage = PortableDamage()
    private var profile: StreamProfile = .balanced
    private var bitrate: Int?
    private var original = (width: 0, height: 0)
    private var restoreTimer: DispatchSourceTimer?
    private var latest: (CVPixelBuffer, CMTime, CMTime)?
    private var reduced: Bool { width != original.width }
    private var opus: OpaquePointer?
    // Used only by the serial audio queue. One Opus packet carries 20 ms.
    private static let opusFrames = 960
    private var pcmScratch = [Int16]()
    private var encodedScratch = [UInt8]()
    private var bufferedFrames = 0
    private let preferHEVC: Bool
    private let requestedFPS: Int?
    private let audioQueue = DispatchQueue(label: "trunkline.android.audio", qos: .userInitiated)

    deinit { if let opus { opus_encoder_destroy(opus) } }
    func setBitrate(_ kbps: Int) {
        queue.async { [weak self] in
            guard let self, let encoder = self.encoder else { return }
            self.bitrate = kbps * 1000
            VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: kbps * 1000))
        }
    }
    func sendAudio(left: UnsafePointer<Float>, right: UnsafePointer<Float>, stride: Int, frames: Int) {
        guard (1...4096).contains(frames), stride == 1 || stride == 2 else { return }
        func sample(_ v: Float) -> Int16 {
            Int16(max(-1, min(1, v.isFinite ? v : 0)) * 32767)
        }
        func convert(_ destination: UnsafeMutablePointer<Int16>, start: Int, count: Int) {
            for i in 0..<count {
                let source = (start + i) * stride
                destination[i * 2] = sample(left[source])
                destination[i * 2 + 1] = sample(right[source])
            }
        }
        guard let opus else {
            var data = Data(count: frames * 4)
            data.withUnsafeMutableBytes { raw in
                convert(raw.bindMemory(to: Int16.self).baseAddress!, start: 0, count: frames)
            }
            deliver(.audio(AudioPacket(samples: data, frameCount: frames)))
            return
        }
        var offset = 0
        while offset < frames {
            let count = min(frames - offset, Self.opusFrames - bufferedFrames)
            pcmScratch.withUnsafeMutableBufferPointer { buffer in
                convert(buffer.baseAddress! + bufferedFrames * 2, start: offset, count: count)
            }
            bufferedFrames += count
            offset += count
            guard bufferedFrames == Self.opusFrames else { continue }
            let length = opus_encode(opus, pcmScratch, Int32(Self.opusFrames), &encodedScratch, 1275)
            bufferedFrames = 0
            if length > 0 {
                // The wire packet outlives the next encode, so copy only the used bytes.
                let data = encodedScratch.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: Int(length)) }
                deliver(.opusAudio(data))
            } else {
                let data = pcmScratch.withUnsafeBytes { Data($0) }
                deliver(.audio(AudioPacket(samples: data, frameCount: Self.opusFrames)))
            }
        }
    }
    private func frameRate(_ profile: StreamProfile) -> Int {
        StreamFrameRatePolicy.targetFramesPerSecond(for: profile, preStreamDisplayMaximum: requestedFPS ?? 60,
            highRefresh: requestedFPS == 90 || requestedFPS == 120,
            constrained: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
    private let deliver: @Sendable (WireMessage?) -> Void
    private var width = 0, height = 0
    init(display: CGDirectDisplayID, audio: Bool, compressAudio: Bool = false, fps: Int? = nil, hevc: Bool = false, deliver: @escaping @Sendable (WireMessage?) -> Void) {
        preferHEVC = hevc
        requestedFPS = fps
        if audio && compressAudio, let encoder = TrunklineOpusEncoder() {
            opus = encoder
            pcmScratch = [Int16](repeating: 0, count: Self.opusFrames * 2)
            encodedScratch = [UInt8](repeating: 0, count: 1275)
        }
        self.display = display
        self.audio = audio
        self.deliver = deliver
    }
    @MainActor func begin(profile: StreamProfile) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let screen = content.displays.first(where: { $0.displayID == display }) else { throw MacControlError.missingDisplay }
        let config = SCStreamConfiguration()
        let scale = min(2, Double(profile.maximumWidth) / Double(max(screen.width,screen.height)))
        let width = max(2,Int(Double(screen.width)*scale) & ~1)
        let height = max(2,Int(Double(screen.height)*scale) & ~1)
        config.width = width
        config.height = height
        config.showsCursor = true
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(frameRate(profile)))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = audio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        try Task.checkCancellation()
        try await prepare(width: width, height: height, profile: profile)
        try Task.checkCancellation()
        let stream = SCStream(filter: SCContentFilter(display: screen, excludingWindows: []), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if audio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        try Task.checkCancellation()
        capture = stream
        try await stream.startCapture()
        if Task.isCancelled { stop() }
    }
    func prepare(width: Int, height: Int, profile: StreamProfile) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    self.profile = profile
                    original = (width, height)
                    try configureEncoder(width: width, height: height, profile: profile)
                })
            }
        }
    }
    private func configureEncoder(width: Int, height: Int, profile: StreamProfile) throws {
        let settings: [CFString: Any] = [kVTCompressionPropertyKey_RealTime:true,
            kVTCompressionPropertyKey_AllowFrameReordering:false, kVTCompressionPropertyKey_AverageBitRate:bitrate ?? profile.bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate:frameRate(profile), kVTCompressionPropertyKey_MaxKeyFrameInterval:60]
        let fast = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var attempts: [(CMVideoCodecType, CFDictionary?)] = [(kCMVideoCodecType_H264, fast), (kCMVideoCodecType_H264, nil)]
        if preferHEVC {
            let hardware = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
            attempts.insert((kCMVideoCodecType_HEVC, hardware), at: 0)
        }
        for (codec, specification) in attempts {
            var session: VTCompressionSession?
            guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: codec,
                encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
                refcon: nil, compressionSessionOut: &session) == noErr, let session else { continue }
            if VTSessionSetProperties(session, propertyDictionary: settings as CFDictionary) == noErr,
               VTCompressionSessionPrepareToEncodeFrames(session) == noErr {
                if let previous = encoder {
                    VTCompressionSessionCompleteFrames(previous, untilPresentationTimeStamp: .invalid)
                    VTCompressionSessionInvalidate(previous)
                }
                self.width = width
                self.height = height
                forceKey = true
                encoder = session
                return
            }
            VTCompressionSessionInvalidate(session)
        }
        throw MacControlError.unavailable
    }
    func flush() {
        if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) }
    }
    func stop() {
        capture?.stopCapture(completionHandler: nil)
        queue.async { [self] in
            if let encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
            restoreTimer?.cancel()
            restoreTimer = nil
            latest = nil
        }
    }
    func keyframe() { queue.async { self.forceKey = true } }
    func stream(_ stream: SCStream, didStopWithError error: Error) { deliver(nil) }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sample.isValid else { return }
        if type == .audio {
            guard audio, let fmt = sample.formatDescription?.audioStreamBasicDescription,
                  fmt.mSampleRate == 48000, fmt.mChannelsPerFrame == 2, fmt.mBitsPerChannel == 32,
                  fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, (1...4096).contains(sample.numSamples) else { return }
            try? sample.withAudioBufferList { buffers, _ in
                let n = sample.numSamples
                guard buffers.count == 2 || buffers.count == 1,
                      buffers.allSatisfy({ $0.mData != nil && Int($0.mDataByteSize) >= n*8/buffers.count }) else { return }
                let left = buffers[0].mData!.assumingMemoryBound(to: Float.self)
                let right = buffers.count == 1 ? left + 1 : buffers[1].mData!.assumingMemoryBound(to: Float.self)
                sendAudio(left: left, right: right, stride: buffers.count == 1 ? 2 : 1, frames: n)
            }
            return
        }
        guard type == .screen, let buffer = sample.imageBuffer else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]])?.first
        let rects = info?[.dirtyRects] as? [NSValue]
        let coverage = PortableDamage.coverage(rects, width: original.width, height: original.height)
        if !forceKey && coverage == 0 { return }
        submitDesktop(buffer, coverage: coverage, now: CACurrentMediaTime(),
                      timestamp: sample.presentationTimeStamp, duration: sample.duration)
    }

    func submitDesktop(_ buffer: CVPixelBuffer, coverage: Double?, now: Double, timestamp: CMTime, duration: CMTime) {
        updateMotion(coverage, now: now)
        if reduced { latest = (buffer, timestamp, duration) }
        encode(buffer, timestamp: timestamp, duration: duration)
    }

    // VideoToolbox scales the input into the compression session's coded
    // dimensions. Switch only at an IDR and keep the previous session on failure.
    private func updateMotion(_ coverage: Double?, now: Double) {
        guard encoder != nil, profile == .responsive || profile == .dataSaver,
              damage.moving(coverage, now: now) else { return }
        if !reduced {
            do {
                try configureEncoder(width: (original.width * 3 / 4) & ~1,
                                     height: (original.height * 3 / 4) & ~1, profile: profile)
            } catch { damage.reset(at: now); return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.restoreDetail() }
            restoreTimer = timer
            timer.activate()
        }
        restoreTimer?.schedule(deadline: .now() + .milliseconds(1200))
    }

    private func restoreDetail() {
        guard reduced, encoder != nil else { return }
        do {
            try configureEncoder(width: original.width, height: original.height, profile: profile)
        } catch {
            restoreTimer?.schedule(deadline: .now() + .seconds(3))
            return
        }
        damage.reset(at: CACurrentMediaTime())
        restoreTimer?.cancel()
        restoreTimer = nil
        // A static desktop may produce no new samples once scrolling stops.
        if let (buffer, time, duration) = latest {
            latest = nil
            encode(buffer, timestamp: time, duration: duration)
        }
    }
    // VideoToolbox owns the compressed memory. Retain its block until framing
    // completes, and flatten only when the sample has discontiguous storage.
    static func encodedBytes(_ block: CMBlockBuffer) -> Data? {
        let count = block.dataLength
        guard count > 0 else { return nil }
        var pointer: UnsafeMutablePointer<Int8>?
        var contiguous = 0
        if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                       totalLengthOut: nil, dataPointerOut: &pointer) == noErr,
           contiguous == count, let pointer {
            return Data(bytesNoCopy: pointer, count: count, deallocator: .custom { [block] _, _ in
                withExtendedLifetime(block) {}
            })
        }
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: $0.baseAddress!)
        }
        return status == noErr ? bytes : nil
    }
    func encode(_ buffer: CVPixelBuffer, timestamp: CMTime, duration: CMTime) {
        guard let encoder else { return }
        let props = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame:true] as CFDictionary : nil
        forceKey = false
        let result = VTCompressionSessionEncodeFrame(encoder, imageBuffer:buffer, presentationTimeStamp:timestamp,
            duration:duration, frameProperties:props, infoFlagsOut:nil) { [weak self] status, _, frame in
            guard let self, status == noErr, let frame, let format = frame.formatDescription, let block = frame.dataBuffer else {
                self?.keyframe(); return
            }
            let hevc = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
            func parameter(_ i: Int) -> Data? {
                var ptr: UnsafePointer<UInt8>?
                var count = 0
                var length: Int32 = 0
                let status = hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex:i, parameterSetPointerOut:&ptr,
                        parameterSetSizeOut:&count, parameterSetCountOut:nil, nalUnitHeaderLengthOut:&length)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex:i, parameterSetPointerOut:&ptr,
                        parameterSetSizeOut:&count, parameterSetCountOut:nil, nalUnitHeaderLengthOut:&length)
                guard status == noErr, length == 4, let ptr else { return nil }
                return Data(bytes:ptr,count:count)
            }
            let vps = hevc ? parameter(0) : nil
            guard (!hevc || vps != nil), let sps = parameter(hevc ? 1 : 0), let pps = parameter(hevc ? 2 : 1), (1...3_900_000).contains(block.dataLength) else { self.keyframe(); return }
            guard let bytes = Self.encodedBytes(block) else { self.keyframe(); return }
            self.deliver(.video(VideoFrame(bytes:bytes,sps:sps,pps:pps,width:Int(format.dimensions.width),height:Int(format.dimensions.height),vps:vps)))
        }
        if result != noErr { forceKey = true }
    }
}

extension PortableCapture {
    var nativeEnabled: Bool { enabled && UserDefaults.standard.bool(forKey:"portableNative") }
    private var soundAllowed: Bool { UserDefaults.standard.bool(forKey:"portableSound") }
    private var fullInput: Bool { UserDefaults.standard.bool(forKey:"portableInput") && CGPreflightPostEventAccess() }
    func stream(display: CGDirectDisplayID, profile: StreamProfile, audio: Bool, opus: Bool, fps: Int?, hevc: Bool, channel: SecureChannel,
                media: @escaping @MainActor () -> SecureChannel?,
                valid: @escaping @MainActor () -> Bool) {
        stopStream()
        guard nativeEnabled, !audio || soundAllowed else {
            channel.send(.operationError("Enable Android sharing and requested audio on the Mac.", context:.init(.desktop)))
            return
        }
        let token = UUID()
        generation = token
        videoGate = PortableVideoGate()
        quality = AdaptiveStreamPolicy(maximumKbps: profile.bitrate / 1000)
        sampleStart = ProcessInfo.processInfo.systemUptime
        sent = 0; blocked = 0
        // Cap retained packets even when the main actor is stalled. Reserve separate
        // slots so audio cannot displace a video reference or delay its recovery.
        let videoSlots = DispatchSemaphore(value: 2)
        let audioSlots = DispatchSemaphore(value: 4)
        let recoverySlot = DispatchSemaphore(value: 1)
        let stream = PortableStream(display: display, audio:audio, compressAudio:opus, fps:fps, hevc:hevc) { [weak self, weak channel] message in
            let isVideo: Bool
            if case .video = message { isVideo = true } else { isVideo = false }
            let slots = isVideo ? videoSlots : audioSlots
            if message != nil && slots.wait(timeout: .now()) != .success {
                if isVideo && recoverySlot.wait(timeout: .now()) == .success {
                    DispatchQueue.main.async {
                        defer { recoverySlot.signal() }
                        guard let self, self.generation == token else { return }
                        let now = ProcessInfo.processInfo.systemUptime
                        self.observe(backlog: true, now: now)
                        if self.videoGate.action(backlogged: true, key: false, now: now) == .request {
                            self.live?.keyframe()
                        }
                    }
                }
                return
            }
            // Serialize media on its producer queue. The main actor owns permission and session decisions.
            let heldSlot = message != nil
            let encoded = message.flatMap { try? EncodedMedia($0) }
            // Keep the source block and NAL scan off the main actor.
            let key: Bool
            if case .video(let frame) = message { key = frame.isKeyframe } else { key = false }
            DispatchQueue.main.async {
                defer { if heldSlot { slots.signal() } }
                guard let self, self.generation == token, let channel else { return }
                guard valid(), self.nativeEnabled, !audio || self.soundAllowed, let encoded else {
                    self.stopStream()
                    channel.send(.operationError("Streaming stopped. Check the Mac display and permissions.", context:.init(.desktop)))
                    return
                }
                let destination = media() ?? channel
                let udp = self.datagrams.flatMap { $0.active ? $0 : nil }
                let congested = udp?.backlogged ?? destination.mediaBacklogged(kbps: self.quality.currentKbps)
                if isVideo {
                    self.observe(backlog: congested, now: ProcessInfo.processInfo.systemUptime)
                    switch self.videoGate.action(backlogged: congested, key: key,
                                                 now: ProcessInfo.processInfo.systemUptime) {
                    case .request: self.live?.keyframe(); return
                    case .drop: return
                    case .send: break
                    }
                } else if congested { return }
                if let udp { udp.send(encoded, video: isVideo) }
                else { destination.sendMedia(encoded) }
            }
        }
        live = stream
        start = Task {
            do { try await stream.begin(profile:profile) }
            catch {
                if generation == token {
                    stopStream()
                    channel.send(.operationError("Could not start native streaming. Check Screen Recording permission.", context:.init(.desktop)))
                }
            }
        }
    }
    func stopStream() {
        releaseDrag()
        datagrams?.onChange = nil
        datagrams?.stop()
        datagrams = nil
        generation = nil
        start?.cancel()
        start = nil
        live?.stop()
        live = nil
    }
    private func releaseDrag() {
        if let drag { CGEvent(mouseEventSource:nil, mouseType:.leftMouseUp, mouseCursorPosition:drag, mouseButton:.left)?.post(tap:.cghidEventTap) }
        drag = nil
    }
    func handleInput(_ message: WireMessage) {
        guard let display = live?.display, nativeEnabled, fullInput, CGDisplayIsOnline(display) != 0, message.isValidInput else {
            releaseDrag(); return
        }
        switch message {
        case let .pointer(x,y,phase):
            let rect = CGDisplayBounds(display)
            let p = CGPoint(x:rect.minX+x*(rect.width-1), y:rect.minY+y*(rect.height-1))
            func post(_ type: CGEventType, _ button: CGMouseButton = .left) {
                CGEvent(mouseEventSource:nil, mouseType:type, mouseCursorPosition:p, mouseButton:button)?.post(tap:.cghidEventTap)
            }
            switch phase {
            case .move: if drag != nil { drag = p; post(.leftMouseDragged) } else { post(.mouseMoved) }
            case .down: releaseDrag(); drag = p; post(.leftMouseDown)
            case .up: if drag != nil { drag = p; releaseDrag() }
            case .rightClick: post(.rightMouseDown,.right); post(.rightMouseUp,.right)
            }
        case let .scroll(dx,dy):
            CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:2,wheel1:Int32(dy),wheel2:Int32(dx),wheel3:0)?.post(tap:.cghidEventTap)
        case let .key(code,mods):
            for down in [true,false] {
                let event = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down)
                event?.flags = CGEventFlags(rawValue:mods)
                event?.post(tap:.cghidEventTap)
            }
        case let .text(text):
            for scalar in text.unicodeScalars {
                let chars = Array(String(scalar).utf16)
                for down in [true,false] {
                    let event = CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:down)
                    event?.keyboardSetUnicodeString(stringLength:chars.count,unicodeString:chars)
                    event?.post(tap:.cghidEventTap)
                }
            }
        default: break
        }
    }
}
