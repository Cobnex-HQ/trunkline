#import <XCTest/XCTest.h>
#import <VideoToolbox/VideoToolbox.h>
#import "MacDesktopEngine.h"
#import <Limelight.h>
#import <Security/Security.h>

@interface HttpManager : NSObject <NSURLSessionDelegate>
- (instancetype)initWithAddress:(NSString *)address httpsPort:(unsigned short)port serverCert:(NSData *)certificate;
- (void)setServerCert:(NSData *)certificate;
@end

@interface MacCertificateProtectionSpace : NSURLProtectionSpace
@property(nonatomic, assign) SecTrustRef fixtureTrust;
@end
@implementation MacCertificateProtectionSpace
- (SecTrustRef)serverTrust { return self.fixtureTrust; }
@end

@interface MacDesktopEngine (Testing)
- (int)submit:(PDECODE_UNIT)unit;
- (void)recordFrame:(uint32_t)frame time:(double)time;
- (NSDictionary *)networkSample;
- (int)audioSetup:(POPUS_MULTISTREAM_CONFIGURATION)config;
- (void)audioPacket:(char *)bytes length:(int)length;
- (void)audioCleanup;
@end
@interface MacVideoTests : XCTestCase
@end

static void encoded(void *ref, void *source, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    if (status || !sample) return;
    NSMutableData *annex = (__bridge NSMutableData *)ref;
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    const uint8_t prefix[] = {0,0,0,1};
    for (int i=0;i<2;i++) {
        const uint8_t *bytes; size_t size;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,i,&bytes,&size,NULL,NULL)) return;
        [annex appendBytes:prefix length:4]; [annex appendBytes:bytes length:size];
    }
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t size = CMBlockBufferGetDataLength(block);
    NSMutableData *data = [NSMutableData dataWithLength:size];
    CMBlockBufferCopyDataBytes(block,0,size,data.mutableBytes);
    const uint8_t *bytes = data.bytes;
    for (size_t offset=0;offset+4<=size;) {
        uint32_t length; memcpy(&length,bytes+offset,4); length=ntohl(length); offset+=4;
        if (!length || length>size-offset) return;
        [annex appendBytes:prefix length:4]; [annex appendBytes:bytes+offset length:length];
        offset+=length;
    }
}
@implementation MacVideoTests
- (void)testMacDesktopRejectsAChangedPinEvenForASystemRoot {
    CFArrayRef anchors = NULL;
    XCTAssertEqual(SecTrustCopyAnchorCertificates(&anchors), errSecSuccess);
    NSArray *roots = CFBridgingRelease(anchors);
    SecCertificateRef leaf = (__bridge SecCertificateRef)roots.firstObject;
    XCTAssertNotEqual(leaf, NULL);
    if (!leaf) return;
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust = NULL;
    XCTAssertEqual(SecTrustCreateWithCertificates(leaf, policy, &trust), errSecSuccess);
    CFRelease(policy);
    if (!trust) return;
    MacCertificateProtectionSpace *space = [[MacCertificateProtectionSpace alloc] initWithHost:@"localhost" port:47984
        protocol:NSURLProtectionSpaceHTTPS realm:nil authenticationMethod:NSURLAuthenticationMethodServerTrust];
    space.fixtureTrust = trust;
    NSURLAuthenticationChallenge *challenge = [[NSURLAuthenticationChallenge alloc] initWithProtectionSpace:space
        proposedCredential:nil previousFailureCount:0 failureResponse:nil error:nil sender:(id)space];
    HttpManager *manager = [[HttpManager alloc] initWithAddress:@"localhost:47989" httpsPort:47984
        serverCert:[NSData dataWithBytes:"wrong" length:5]];
    [manager URLSession:NSURLSession.sharedSession didReceiveChallenge:challenge
        completionHandler:^(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential) {
            XCTAssertEqual(disposition, NSURLSessionAuthChallengeCancelAuthenticationChallenge);
            XCTAssertNil(credential);
        }];
    [manager setServerCert:CFBridgingRelease(SecCertificateCopyData(leaf))];
    [manager URLSession:NSURLSession.sharedSession didReceiveChallenge:challenge
        completionHandler:^(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential) {
            XCTAssertEqual(disposition, NSURLSessionAuthChallengeUseCredential);
            XCTAssertNotNil(credential);
        }];
    CFRelease(trust);
}

- (void)testRecentFrameGapsUseExpectedFramesAndExpire {
    MacDesktopEngine *engine = [MacDesktopEngine new];
    double now = CACurrentMediaTime();
    XCTAssertNil([engine networkSample]);
    [engine recordFrame:10 time:now - 2.1];
    [engine recordFrame:11 time:now - 1];
    [engine recordFrame:13 time:now];
    XCTAssertEqualWithAccuracy([[engine networkSample][@"loss"] doubleValue], 0.25, 0.0001);
    MacDesktopEngine *old = [MacDesktopEngine new];
    [old recordFrame:10 time:now - 10];
    [old recordFrame:11 time:now - 7];
    XCTAssertNil([old networkSample]);
}
- (void)testMalformedVideoRequestsAKeyframe {
    MacDesktopEngine *engine = [MacDesktopEngine new];
    DECODE_UNIT unit = {0};
    XCTAssertEqual([engine submit:&unit], DR_NEED_IDR);
    LENTRY missing = {.length = 4};
    unit.bufferList = &missing;
    unit.fullLength = 4;
    XCTAssertEqual([engine submit:&unit], DR_NEED_IDR);
    uint8_t truncated[] = {0,0,1};
    missing.data = (char *)truncated;
    missing.length = 3;
    XCTAssertEqual([engine submit:&unit], DR_NEED_IDR);
    unit.fullLength = 9*1024*1024;
    XCTAssertEqual([engine submit:&unit], DR_NEED_IDR);
}
- (void)testRealH264FrameDecodesThroughTheNativeRenderer {
    NSMutableData *annex = [NSMutableData new];
    VTCompressionSessionRef encoder = NULL;
    XCTAssertEqual(VTCompressionSessionCreate(NULL,64,64,kCMVideoCodecType_H264,NULL,NULL,NULL,encoded,(__bridge void *)annex,&encoder), noErr);
    if (!encoder) return;
    VTSessionSetProperty(encoder,kVTCompressionPropertyKey_RealTime,kCFBooleanTrue);
    VTSessionSetProperty(encoder,kVTCompressionPropertyKey_AllowFrameReordering,kCFBooleanFalse);
    CVPixelBufferRef pixel = NULL;
    XCTAssertEqual(CVPixelBufferCreate(NULL,64,64,kCVPixelFormatType_32BGRA,(__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}},&pixel),noErr);
    if (!pixel) { CFRelease(encoder); return; }
    CVPixelBufferLockBaseAddress(pixel,0);
    memset(CVPixelBufferGetBaseAddress(pixel),127,CVPixelBufferGetBytesPerRow(pixel)*64);
    CVPixelBufferUnlockBaseAddress(pixel,0);
    XCTAssertEqual(VTCompressionSessionEncodeFrame(encoder,pixel,CMTimeMake(1,60),CMTimeMake(1,60),NULL,NULL,NULL),noErr);
    VTCompressionSessionCompleteFrames(encoder,kCMTimeInvalid);
    VTCompressionSessionInvalidate(encoder); CFRelease(encoder); CVPixelBufferRelease(pixel);
    XCTAssertGreaterThan(annex.length,0u);
    MacDesktopEngine *engine = [MacDesktopEngine new];
    LENTRY entry = {.data = annex.mutableBytes, .length = (int)annex.length, .bufferType = BUFFER_TYPE_PICDATA};
    DECODE_UNIT unit = {.fullLength = (int)annex.length, .bufferList = &entry, .frameType = FRAME_TYPE_IDR};
    XCTAssertEqual([engine submit:&unit],DR_OK);
    // Split the first Annex B delimiter across network entries.
    LENTRY tail = {.data = entry.data + 2, .length = entry.length - 2, .bufferType = BUFFER_TYPE_PICDATA};
    entry.length = 2;
    entry.next = &tail;
    unit.frameNumber++;
    XCTAssertEqual([engine submit:&unit],DR_OK);
    XCTestExpectation *ready = [[XCTNSPredicateExpectation alloc] initWithPredicate:[NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
        return engine.displayLayer.readyForDisplay;
    }] object:engine];
    XCTAssertEqual([XCTWaiter waitForExpectations:@[ready] timeout:5],XCTWaiterResultCompleted);
    XCTAssertNotEqual(engine.displayLayer.sampleBufferRenderer.status,AVQueuedSampleBufferRenderingStatusFailed);
}
// Feed Annex B H.264 with access-unit delimiters. Never capture the user's screen or microphone.
- (void)testSyntheticPlaybackAtRequestedRate {
    NSString *path = NSProcessInfo.processInfo.environment[@"TRUNKLINE_SYNTHETIC_PATH"];
    XCTSkipIf(!path.length, @"Set TEST_RUNNER_TRUNKLINE_SYNTHETIC_PATH to the H.264 fixture");
    NSDictionary *environment = NSProcessInfo.processInfo.environment;
    int fps = [environment[@"TRUNKLINE_SYNTHETIC_FPS"] intValue] ?: 60;
    int seconds = [environment[@"TRUNKLINE_SYNTHETIC_SECONDS"] intValue] ?: 30;
    if ((fps != 60 && fps != 90 && fps != 120) || (seconds != 30 && seconds != 60 && seconds != 120)) {
        XCTFail(@"Unsupported synthetic playback configuration");
        return;
    }
    int frameCount = fps * seconds;
    NSData *data = [NSData dataWithContentsOfFile:path];
    const uint8_t *bytes = data.bytes;
    NSMutableArray<NSNumber *> *offsets = [NSMutableArray new];
    for (NSUInteger i=0; i+5<data.length; i++) {
        if (!memcmp(bytes+i, (uint8_t[]){0,0,0,1,9}, 5)) [offsets addObject:@(i)];
    }
    XCTAssertEqual(offsets.count, (NSUInteger)frameCount);
    if (offsets.count != frameCount) return;
    [offsets addObject:@(data.length)];
    MacDesktopEngine *engine = [MacDesktopEngine new];
    OPUS_MULTISTREAM_CONFIGURATION config = {.sampleRate=48000,.channelCount=2,.streams=1,.coupledStreams=1,.mapping={0,1}};
    int setup = [engine audioSetup:&config];
    XCTAssertEqual(setup,0);
    if (setup) return;
    // One 20 ms Opus silence packet per 960 stereo samples.
    char silence[] = {(char)0xfc,(char)0xff,(char)0xfe};
    int audio = 0, rejected = 0, peak = 0;
    double start = CACurrentMediaTime();
    for (int i=0; i<frameCount; i++) @autoreleasepool {
        double delay = start + i/(double)fps - CACurrentMediaTime();
        if (delay>0) [NSThread sleepForTimeInterval:delay];
        while (audio*fps <= i*50) {
            [engine audioPacket:silence length:sizeof(silence)];
            audio++;
            @synchronized(engine) {
                peak = MAX(peak, [[engine valueForKey:@"queuedAudioFrames"] intValue]);
            }
        }
        NSUInteger offset = offsets[i].unsignedIntegerValue;
        LENTRY entry = {.data=(char *)bytes+offset,.length=(int)(offsets[i+1].unsignedIntegerValue-offset),.bufferType=BUFFER_TYPE_PICDATA};
        DECODE_UNIT unit = {.frameNumber=i+1,.fullLength=entry.length,.bufferList=&entry};
        if ([engine submit:&unit]!=DR_OK) rejected++;
    }
    double elapsed = CACurrentMediaTime()-start;
    [NSThread sleepForTimeInterval:0.3];
    @synchronized(engine) {
        XCTAssertEqual([[engine valueForKey:@"queuedAudioFrames"] intValue],0);
    }
    NSUInteger allocations = [[engine valueForKey:@"audioBufferAllocations"] unsignedIntegerValue];
    NSUInteger scheduled = [[engine valueForKey:@"audioBuffersScheduled"] unsignedIntegerValue];
    NSLog(@"Audio buffers scheduled=%lu allocated=%lu", (unsigned long)scheduled, (unsigned long)allocations);
    XCTAssertLessThanOrEqual(allocations, 3u);
    XCTAssertGreaterThanOrEqual(scheduled, audio * 99 / 100);
    [engine audioCleanup];
    XCTAssertGreaterThan(peak,0);
    XCTAssertEqual(rejected,0);
    XCTAssertEqual(audio, seconds * 50);
    XCTAssertLessThan(elapsed, seconds + 0.5);
    XCTAssertTrue(engine.displayLayer.readyForDisplay);
    XCTestExpectation *metrics = [self expectationWithDescription:@"Renderer metrics"];
    [engine.displayLayer.sampleBufferRenderer loadVideoPerformanceMetricsWithCompletionHandler:^(AVVideoPerformanceMetrics *stats) {
        NSLog(@"Synthetic playback %.3fs submitted=%llu rejected=%d measured=%ld dropped=%ld packets=%d peak=%d",elapsed,engine.submittedVideoFrames,rejected,(long)stats.totalNumberOfFrames,(long)stats.numberOfDroppedFrames,audio,peak);
        XCTAssertNotNil(stats);
        XCTAssertEqual(stats.totalNumberOfFrames,frameCount);
        XCTAssertLessThanOrEqual(stats.numberOfDroppedFrames,frameCount / 100); // At most 1% on a busy Mac.
        [metrics fulfill];
    }];
    [self waitForExpectations:@[metrics] timeout:5];
}
@end
