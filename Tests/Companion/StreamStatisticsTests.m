#import "TrunklinePlayback.h"
#import <XCTest/XCTest.h>
#import <QuartzCore/QuartzCore.h>
#import "StreamManager.h"
#import "VideoDecoderRenderer.h"
#import "TrunklineStream.h"

@interface NSObject (FixtureDesktopSettings)
- (id)getSettings;
@end

// Use the production formatter and substitute only the connection's counters.
// No stream is started and no real host or credentials are accessed.
@interface FixtureStatisticsConnection : Connection
@property(nonatomic) video_stats_t sample;
@property(nonatomic) BOOL available;
@end
@implementation FixtureStatisticsConnection
- (BOOL)getVideoStats:(video_stats_t *)stats { *stats = self.sample; return self.available; }
- (NSString *)getActiveCodecName { return @"HEVC"; }
@end

extern CMBlockBufferRef TrunklineConvertAnnexB(CMBlockBufferRef source, uint8_t *bytes, size_t length);

@interface StreamStatisticsTests : XCTestCase
@end
extern OSStatus TLWrapFrame(void *data, size_t length, CMBlockBufferRef *out);

@implementation StreamStatisticsTests
- (void)testFrameReuseWaitsForFinalCoreMediaRelease {
    void *bytes = TLFrameAllocate(16384);
    XCTAssertTrue(bytes != NULL);
    CMBlockBufferRef block = NULL;
    XCTAssertEqual(TLWrapFrame(bytes, 16384, &block), noErr);
    if (!block) { free(bytes); return; }
    CFRetain(block);
    CFRelease(block);
    void *other = TLFrameAllocate(16384);
    XCTAssertTrue(other != bytes);
    CFRelease(block);
    void *again = TLFrameAllocate(16384);
    XCTAssertTrue(again == bytes);
    free(again);
    free(other);
}

- (void)testPCMOverflowWrapAndUnderrun {
    TLPCM q;
    TLReset(&q, 8);
    atomic_store(&q.written, UINT32_MAX - 2);
    atomic_store(&q.read, UINT32_MAX - 2);
    unsigned char bytes[8];
    XCTAssertTrue(TLWrite(&q, "ABCDEFGH", 8));
    XCTAssertFalse(TLWrite(&q, "I", 1));
    XCTAssertEqual(TLRead(&q, bytes, 3), 3u);
    XCTAssertEqual(memcmp(bytes, "ABC", 3), 0);
    XCTAssertTrue(TLWrite(&q, "IJ", 2));
    XCTAssertEqual(TLRead(&q, bytes, 8), 7u);
    XCTAssertEqual(memcmp(bytes, "DEFGHIJ", 8), 0);
}

- (void)testJitterProtectionExpiresAndNeverHoldsLastFrame {
    int guardTicks = 0;
    XCTAssertEqual(TLFrameBudget(0, true, 1./60, 60, &guardTicks), 0);
    XCTAssertEqual(TLFrameBudget(2, true, 1./60, 60, &guardTicks), 1);
    for (int i = 0; i < 30; ++i)
        XCTAssertEqual(TLFrameBudget(1, true, 1./60, 60, &guardTicks), 1);
    XCTAssertEqual(TLFrameBudget(2, true, 1./60, 60, &guardTicks), 2);
    XCTAssertEqual(TLFrameBudget(20, false, 1./60, 60, &guardTicks), 4);
    guardTicks = 20;
    XCTAssertEqual(TLFrameBudget(2, true, 1./30, 60, &guardTicks), 2);
}

- (void)testAnnexBDelimitersAtVectorBoundariesAndShortTails {
    for (size_t width = 3; width <= 4; width++) {
        for (size_t payload = 1; payload <= 96; payload++) {
            // Include escaped zero runs and isolated 01 bytes in the payload.
            const uint8_t pattern[] = {0x65, 0, 0, 3, 1, 1, 0x42};
            size_t size = 4 + payload + width + 1;
            uint8_t *input = calloc(1, size);
            input[3] = 1;
            for (size_t j = 0; j < payload; j++) input[4+j] = pattern[j % sizeof(pattern)];
            input[3+payload] = 0x55;
            input[size-2] = 1;
            input[size-1] = 0x41;
            uint8_t expected[105] = {0};
            expected[3] = (uint8_t)payload;
            memcpy(expected+4, input+4, payload);
            expected[7+payload] = 1;
            expected[8+payload] = 0x41;
            CMBlockBufferRef source = NULL;
            XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(NULL,input,size,kCFAllocatorMalloc,NULL,0,size,0,&source),noErr);
            CMBlockBufferRef output = TrunklineConvertAnnexB(source,input,size);
            CFRelease(source);
            XCTAssertTrue(output != NULL);
            if (!output) return;
            uint8_t actual[105] = {0};
            XCTAssertEqual(CMBlockBufferGetDataLength(output),payload+9);
            XCTAssertEqual(CMBlockBufferCopyDataBytes(output,0,payload+9,actual),noErr);
            XCTAssertEqual(memcmp(expected,actual,payload+9),0);
            CFRelease(output);
        }
    }
}

- (void)testMixedAndFourByteAnnexBFrames {
    uint8_t four[] = {0,0,0,1,0x65,42,0,0,0,1,0x41};
    uint8_t mixed[] = {0,0,1,0x65,42,0,0,0,1,0x41};
    uint8_t broken[] = {0,0,1,0,0,1,0x41};
    uint8_t expected[] = {0,0,0,2,0x65,42,0,0,0,1,0x41};
    for (int i=0; i<3; i++) {
        size_t size = i==0 ? sizeof(four) : (i==1 ? sizeof(mixed) : sizeof(broken));
        uint8_t *data = i==0 ? four : (i==1 ? mixed : broken);
        CMBlockBufferRef source = NULL;
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(NULL,data,size,kCFAllocatorNull,NULL,0,size,0,&source),noErr);
        CMBlockBufferRef result = TrunklineConvertAnnexB(source,data,size);
        if (i==2) XCTAssertTrue(result == NULL);
        else if (result) {
            uint8_t actual[sizeof(expected)];
            XCTAssertEqual(CMBlockBufferGetDataLength(result),sizeof(expected));
            XCTAssertEqual(CMBlockBufferCopyDataBytes(result,0,sizeof(actual),actual),noErr);
            XCTAssertEqual(memcmp(expected,actual,sizeof(expected)),0);
            XCTAssertEqual(result==source,i==0);
        } else XCTFail("Expected a converted frame");
        if (result) CFRelease(result);
        CFRelease(source);
    }
}

- (void)testDesktopLaunchRequestsH264EvenWhenTheHostAdvertisesHEVC {
    NSObject *host = [NSClassFromString(@"TemporaryHost") new];
    XCTAssertNotNil(host);
    [host setValue:@"127.0.0.1:47989" forKey:@"activeAddress"];
    [host setValue:@47984 forKey:@"httpsPort"];
    [host setValue:[NSData dataWithBytes:"fixture" length:7] forKey:@"serverCert"];
    [host setValue:@(SCM_H264 | SCM_HEVC) forKey:@"serverCodecModeSupport"];
    TrunklineStream *stream = [TrunklineStream new];
    [stream setValue:host forKey:@"host"];

    StreamConfiguration *config = [stream configurationForApp:@"1" title:@"Desktop" width:1280 height:720
        fps:60 bitrate:4000 directTouch:YES framePacing:NO stats:NO];

    XCTAssertNotNil(config);
    XCTAssertEqual(config.supportedVideoFormats, VIDEO_FORMAT_H264);
    id settings = [[NSClassFromString(@"DataManager") new] getSettings];
    XCTAssertEqualObjects([settings valueForKey:@"preferredCodec"], @1); // CODEC_PREF_H264
    [stream cancel];
}

- (void)testUnsupportedVideoCodecRequestsRecoveryWithoutTerminatingTheApp {
    VideoDecoderRenderer *renderer = [[VideoDecoderRenderer alloc] initWithView:[UIView new]
        callbacks:nil streamAspectRatio:16.0f / 9.0f useFramePacing:NO];
    [renderer setupWithVideoFormat:0 width:1920 height:1080 frameRate:60];
    DECODE_UNIT unit = {0}; unit.frameType = FRAME_TYPE_IDR;
    // Picture buffers transfer ownership to the decoder, including on error.
    unsigned char *picture = calloc(1, 8);
    XCTAssertEqual([renderer submitDecodeBuffer:picture length:8 bufferType:BUFFER_TYPE_PICDATA decodeUnit:&unit], DR_NEED_IDR);
}
- (StreamManager *)managerWithConnection:(FixtureStatisticsConnection *)connection host:(NSString *)host {
    StreamConfiguration *config = [StreamConfiguration new];
    config.width = 1920; config.height = 1080; config.host = host;
    StreamManager *manager = [[StreamManager alloc] initWithConfig:config renderView:nil connectionCallbacks:nil];
    [manager setValue:connection forKey:@"connection"];
    return manager;
}
- (video_stats_t)recentSample {
    CFTimeInterval end = CACurrentMediaTime() - 0.1;
    return (video_stats_t){.startTime = end - 2, .endTime = end,
        .totalFrames = 120, .receivedFrames = 114, .networkDroppedFrames = 6,
        .totalHostProcessingLatency = 800, .framesWithHostProcessingLatency = 20,
        .minHostProcessingLatency = 20, .maxHostProcessingLatency = 70};
}
- (void)testStatisticsReportReceivedFramesAndFractionLostRatherThanLossPerSecond {
    FixtureStatisticsConnection *connection = [FixtureStatisticsConnection new];
    connection.available = YES; connection.sample = [self recentSample];
    NSString *text = [[self managerWithConnection:connection host:@"192.0.2.1"] getStatsOverlayText];
    XCTAssertTrue([text containsString:@"57.00 fps"], @"Received FPS must exclude the six lost frames: %@", text);
    XCTAssertTrue([text containsString:@"5.00%"], @"Six losses out of 120 expected frames is 5%%, not 3%%: %@", text);
    XCTAssertTrue([text containsString:@"4.0 ms"], @"Host samples are tenths of a millisecond: %@", text);
    XCTAssertFalse([text containsString:@"Average network latency"], @"Transport RTT is not glass-to-glass or one-way network latency");
}
- (void)testMissingAndInvalidSamplesDoNotShowInventedRates {
    FixtureStatisticsConnection *connection = [FixtureStatisticsConnection new];
    StreamManager *manager = [self managerWithConnection:connection host:@"192.0.2.1"];
    XCTAssertNil([manager getStatsOverlayText]);
    connection.available = YES;
    video_stats_t sample = [self recentSample]; sample.endTime = sample.startTime;
    connection.sample = sample; XCTAssertNil([manager getStatsOverlayText]);
    sample = [self recentSample]; sample.startTime = NAN;
    connection.sample = sample; XCTAssertNil([manager getStatsOverlayText]);
    sample = [self recentSample]; sample.totalFrames = 0;
    connection.sample = sample; XCTAssertNil([manager getStatsOverlayText]);
    sample = [self recentSample]; sample.networkDroppedFrames = -1;
    connection.sample = sample; XCTAssertNil([manager getStatsOverlayText]);
}
- (void)testStalledStreamDoesNotKeepDisplayingTheLastHealthyFrameRate {
    FixtureStatisticsConnection *connection = [FixtureStatisticsConnection new];
    connection.available = YES;
    video_stats_t sample = [self recentSample]; sample.startTime -= 10; sample.endTime -= 10;
    connection.sample = sample;
    NSString *text = [[self managerWithConnection:connection host:@"192.0.2.1"] getStatsOverlayText];
    XCTAssertEqualObjects(text, @"No recent video");
}
- (void)testLoopbackTransportLatencyIsNotPresentedAsTheRemoteMacNetworkLatency {
    FixtureStatisticsConnection *connection = [FixtureStatisticsConnection new];
    connection.available = YES; connection.sample = [self recentSample];
    for (NSString *host in @[@"127.0.0.1", @"127.0.0.1:47989", @"[::1]:47989", @"localhost:47989"]) {
        NSString *text = [[self managerWithConnection:connection host:host] getStatsOverlayText];
        XCTAssertTrue([text containsString:@"Local transport RTT"], @"Away proxy RTT must be explicitly scoped: %@", text);
    }
}
@end
