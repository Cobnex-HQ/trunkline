import AppKit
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

@MainActor
final class PortableCapture {
    private var videoGate = PortableVideoGate()
    private var live: PortableStream?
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
            result.append("androidStreamV1")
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
    private let deliver: @Sendable (WireMessage?) -> Void
    private var width = 0, height = 0
    init(display: CGDirectDisplayID, audio: Bool, deliver: @escaping @Sendable (WireMessage?) -> Void) {
        self.display = display
        self.audio = audio
        self.deliver = deliver
    }
    @MainActor func begin(profile: StreamProfile) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let screen = content.displays.first(where: { $0.displayID == display }) else { throw MacControlError.missingDisplay }
        let config = SCStreamConfiguration()
        let scale = min(2, Double(profile.maximumWidth) / Double(max(screen.width,screen.height)))
        width = max(2,Int(Double(screen.width)*scale) & ~1)
        height = max(2,Int(Double(screen.height)*scale) & ~1)
        config.width = width
        config.height = height
        config.showsCursor = true
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(profile.framesPerSecond))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = audio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        try Task.checkCancellation()
        try prepare(width: width, height: height, profile: profile)
        let stream = SCStream(filter: SCContentFilter(display: screen, excludingWindows: []), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if audio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        try Task.checkCancellation()
        capture = stream
        try await stream.startCapture()
        if Task.isCancelled { stop() }
    }
    func prepare(width: Int, height: Int, profile: StreamProfile) throws {
        self.width = width
        self.height = height
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &session) == noErr, let session else { throw MacControlError.unavailable }
        encoder = session
        let settings: [CFString: Any] = [kVTCompressionPropertyKey_RealTime:true,
            kVTCompressionPropertyKey_AllowFrameReordering:false, kVTCompressionPropertyKey_AverageBitRate:profile.bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate:profile.framesPerSecond, kVTCompressionPropertyKey_MaxKeyFrameInterval:60]
        guard VTSessionSetProperties(session, propertyDictionary: settings as CFDictionary) == noErr else { throw MacControlError.unavailable }
    }
    func flush() {
        if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) }
    }
    func stop() {
        capture?.stopCapture(completionHandler: nil)
        queue.async { [self] in
            if let encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
        }
    }
    func keyframe() { queue.async { self.forceKey = true } }
    func stream(_ stream: SCStream, didStopWithError error: Error) { deliver(nil) }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sample.isValid, encoder != nil else { return }
        if type == .audio {
            guard audio, let fmt = sample.formatDescription?.audioStreamBasicDescription,
                  fmt.mSampleRate == 48000, fmt.mChannelsPerFrame == 2, fmt.mBitsPerChannel == 32,
                  fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, (1...4096).contains(sample.numSamples) else { return }
            try? sample.withAudioBufferList { buffers, _ in
                let n = sample.numSamples
                guard buffers.count == 2 || buffers.count == 1,
                      buffers.allSatisfy({ $0.mData != nil && Int($0.mDataByteSize) >= n*8/buffers.count }) else { return }
                var data = Data(count:n*4)
                data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    let pcm = raw.bindMemory(to:Int16.self)
                    for c in 0..<2 {
                        let source = buffers[c % buffers.count].mData!.assumingMemoryBound(to: Float.self)
                        for i in 0..<n {
                            let v = source[buffers.count == 2 ? i : 2*i+c]
                            pcm[2*i+c] = Int16(max(-1,min(1,v.isFinite ? v : 0))*32767)
                        }
                    }
                }
                deliver(.audio(AudioPacket(samples:data,frameCount:n)))
            }
            return
        }
        guard type == .screen, let buffer = sample.imageBuffer else { return }
        encode(buffer, timestamp: sample.presentationTimeStamp, duration: sample.duration)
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
            func parameter(_ i: Int) -> Data? {
                var ptr: UnsafePointer<UInt8>?
                var count = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex:i, parameterSetPointerOut:&ptr,
                    parameterSetSizeOut:&count, parameterSetCountOut:nil, nalUnitHeaderLengthOut:nil) == noErr, let ptr else { return nil }
                return Data(bytes:ptr,count:count)
            }
            guard let sps = parameter(0), let pps = parameter(1), (1...3_900_000).contains(block.dataLength) else { self.keyframe(); return }
            var bytes = Data(count:block.dataLength)
            guard bytes.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset:0, dataLength:block.dataLength, destination:$0.baseAddress!) }) == noErr else { return }
            self.deliver(.video(VideoFrame(bytes:bytes,sps:sps,pps:pps,width:self.width,height:self.height)))
        }
        if result != noErr { forceKey = true }
    }
}

extension PortableCapture {
    var nativeEnabled: Bool { enabled && UserDefaults.standard.bool(forKey:"portableNative") }
    private var soundAllowed: Bool { UserDefaults.standard.bool(forKey:"portableSound") }
    private var fullInput: Bool { UserDefaults.standard.bool(forKey:"portableInput") && CGPreflightPostEventAccess() }
    func stream(display: CGDirectDisplayID, profile: StreamProfile, audio: Bool, channel: SecureChannel,
                valid: @escaping @MainActor () -> Bool) {
        stopStream()
        guard nativeEnabled, !audio || soundAllowed else {
            channel.send(.operationError("Enable Android sharing and requested audio on the Mac.", context:.init(.desktop)))
            return
        }
        let token = UUID()
        generation = token
        videoGate = PortableVideoGate()
        let stream = PortableStream(display: display, audio:audio) { [weak self, weak channel] message in
            DispatchQueue.main.async {
                guard let self, self.generation == token, let channel else { return }
                guard valid(), self.nativeEnabled, !audio || self.soundAllowed, let message else {
                    self.stopStream()
                    channel.send(.operationError("Streaming stopped. Check the Mac display and permissions.", context:.init(.desktop)))
                    return
                }
                if case .video(let frame) = message {
                    switch self.videoGate.action(backlogged: channel.mediaBacklogged, key: frame.isKeyframe,
                                                 now: ProcessInfo.processInfo.systemUptime) {
                    case .request: self.live?.keyframe(); return
                    case .drop: return
                    case .send: break
                    }
                } else if channel.mediaBacklogged { return }
                channel.send(message)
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
