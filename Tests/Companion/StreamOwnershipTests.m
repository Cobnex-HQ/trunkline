#import <XCTest/XCTest.h>
#import "StreamManager.h"
#import "StreamConfiguration.h"
#import "TrunklineStream.h"
#import "CryptoManager.h"
#import <Limelight.h>
#import <Security/Security.h>
#import <Network/Network.h>

// The production superclass imports Core Data headers generated for the app target.
@interface TrunklineDesktopHTTPManager : NSObject <NSURLSessionDelegate>
- (instancetype)initWithAddress:(NSString *)address httpsPort:(unsigned short)port serverCert:(NSData *)certificate;
- (void)setServerCert:(NSData *)certificate;
@end

@interface UIViewController (TrunklineStreamBackgroundTest)
- (void)applicationDidEnterBackground:(UIApplication *)application;
- (void)stageFailed:(const char *)stageName withError:(int)errorCode portTestFlags:(int)portTestFlags;
- (void)connectionTerminated:(int)errorCode;
- (void)launchFailed:(NSString *)message;
@end

@interface DesktopCertificateProtectionSpace : NSURLProtectionSpace
@property(nonatomic, assign) SecTrustRef fixtureTrust;
@end
@implementation DesktopCertificateProtectionSpace
- (SecTrustRef)serverTrust { return self.fixtureTrust; }
@end

extern BOOL TrunklineDesktopStreamAvailable(void);

@interface DelayedStopConnection : NSObject
@property(nonatomic, copy) dispatch_block_t completion;
@end
@implementation DelayedStopConnection
- (void)terminateWithCompletion:(dispatch_block_t)completion { self.completion = completion; }
@end

@interface StreamOwnershipTests : XCTestCase
@end
@implementation StreamOwnershipTests
- (void)testStoppingDesktopLaunchClosesTheInFlightHTTPConnection {
    XCTestExpectation *ready = [self expectationWithDescription:@"Loopback listener ready"];
    XCTestExpectation *request = [self expectationWithDescription:@"Desktop launch preflight sent"];
    XCTestExpectation *closed = [self expectationWithDescription:@"Closing the viewer closes HTTP"];
    dispatch_queue_t queue = dispatch_queue_create("trunkline.tests.launch-cancellation", DISPATCH_QUEUE_SERIAL);
    nw_parameters_t parameters = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_listener_t listener = nw_listener_create_with_port("0", parameters);
    XCTAssertNotNil(listener);
    if (!listener) return;
    __block nw_connection_t peer;
    nw_listener_set_queue(listener, queue);
    nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) {
        if (state == nw_listener_state_ready) [ready fulfill];
    });
    nw_listener_set_new_connection_handler(listener, ^(nw_connection_t connection) {
        peer = connection;
        nw_connection_set_queue(connection, queue);
        nw_connection_start(connection);
        nw_connection_receive(connection, 1, 65536, ^(dispatch_data_t content, nw_content_context_t context, bool done, nw_error_t error) {
            if (content) [request fulfill];
            nw_connection_receive(connection, 1, 65536, ^(dispatch_data_t after, nw_content_context_t finalContext, bool finished, nw_error_t finalError) {
                if (finished || finalError) [closed fulfill];
            });
        });
    });
    nw_listener_start(listener);
    [self waitForExpectations:@[ready] timeout:3];
    StreamConfiguration *config = [StreamConfiguration new];
    config.host = [NSString stringWithFormat:@"127.0.0.1:%hu", nw_listener_get_port(listener)];
    StreamManager *manager = [[StreamManager alloc] initWithConfig:config renderView:[UIView new] connectionCallbacks:nil];
    NSOperationQueue *operations = [NSOperationQueue new];
    [operations addOperation:manager];
    [self waitForExpectations:@[request] timeout:3];
    [manager stopStream];
    [self waitForExpectations:@[closed] timeout:1.5];
    dispatch_sync(queue, ^{ if (peer) nw_connection_cancel(peer); });
    nw_listener_cancel(listener);
}

- (void)testDesktopHTTPSRejectsAChangedPinAndAcceptsOnlyTheMatchingLeaf {
    [CryptoManager generateKeyPairUsingSSL];
    NSData *der = [CryptoManager pemToDer:[CryptoManager readCertFromFile]];
    SecCertificateRef certificate = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
    XCTAssertNotEqual(certificate, NULL);
    if (!certificate) return;
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust = NULL;
    XCTAssertEqual(SecTrustCreateWithCertificates(certificate, policy, &trust), errSecSuccess);
    CFRelease(policy);
    CFRelease(certificate);
    if (!trust) return;
    DesktopCertificateProtectionSpace *space = [[DesktopCertificateProtectionSpace alloc] initWithHost:@"localhost"
        port:47984 protocol:NSURLProtectionSpaceHTTPS realm:nil authenticationMethod:NSURLAuthenticationMethodServerTrust];
    space.fixtureTrust = trust;
    NSURLAuthenticationChallenge *challenge = [[NSURLAuthenticationChallenge alloc] initWithProtectionSpace:space
        proposedCredential:nil previousFailureCount:0 failureResponse:nil error:nil sender:(id)space];
    NSURLSession *session = NSURLSession.sharedSession;
    TrunklineDesktopHTTPManager *manager = [[TrunklineDesktopHTTPManager alloc] initWithAddress:@"localhost:47989"
        httpsPort:47984 serverCert:[NSData dataWithBytes:"wrong" length:5]];
    [manager URLSession:session didReceiveChallenge:challenge completionHandler:^(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential) {
        XCTAssertEqual(disposition, NSURLSessionAuthChallengeCancelAuthenticationChallenge);
        XCTAssertNil(credential);
    }];
    [manager setServerCert:der];
    [manager URLSession:session didReceiveChallenge:challenge completionHandler:^(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential) {
        XCTAssertEqual(disposition, NSURLSessionAuthChallengeUseCredential);
        XCTAssertNotNil(credential);
    }];
    CFRelease(trust);
}

- (void)testDesktopLaunchFailureReturnsTheErrorToRecoveryWithoutASecondAlert {
    TrunklineStream *engine = [TrunklineStream new];
    XCTestExpectation *failure = [self expectationWithDescription:@"Launch failure forwarded"];
    engine.launchFailure = ^(NSString *message, BOOL pairingRejected) {
        XCTAssertEqualObjects(message, @"Launch rejected");
        XCTAssertTrue(pairingRejected);
        [failure fulfill];
    };
    UIViewController *viewer = [engine streamControllerWithConfig:[StreamConfiguration new]
                                                             close:^{ XCTFail(@"The launch error has its own handler"); }
                                                   workspaceAction:^(NSString *action) {}];
    [(id<TrunklineDesktopLaunchFailureHandling>)viewer desktopLaunchFailed:@"Launch rejected" pairingRejected:YES];
    [self waitForExpectations:@[failure] timeout:2];
    XCTAssertNil(viewer.presentedViewController);
}

- (void)testRTSPTimeoutAsksTrunklineToRetryWithoutTheLegacyAlert {
    TrunklineStream *engine = [TrunklineStream new];
    XCTestExpectation *retry = [self expectationWithDescription:@"RTSP reported as recoverable"];
    engine.retryableFailure = ^(NSString *message, BOOL videoStalled) {
        XCTAssertTrue([message containsString:@"desktop"]);
        XCTAssertFalse(videoStalled);
        [retry fulfill];
    };
    UIViewController *viewer = [engine streamControllerWithConfig:[StreamConfiguration new]
                                                             close:^{ XCTFail(@"A retry is not an explicit close"); }
                                                   workspaceAction:^(NSString *action) {}];
    [viewer stageFailed:"RTSP handshake" withError:ETIMEDOUT portTestFlags:ML_PORT_FLAG_TCP_48010];
    [self waitForExpectations:@[retry] timeout:2];
    XCTAssertNil(viewer.presentedViewController);
}

- (void)testMissingVideoFrameRequestsALighterRecoveryStream {
    TrunklineStream *engine = [TrunklineStream new];
    XCTestExpectation *retry = [self expectationWithDescription:@"No usable video reported as recoverable"];
    engine.retryableFailure = ^(NSString *message, BOOL videoStalled) {
        XCTAssertTrue(videoStalled);
        [retry fulfill];
    };
    UIViewController *viewer = [engine streamControllerWithConfig:[StreamConfiguration new]
                                                             close:^{ XCTFail(@"A retry is not an explicit close"); }
                                                   workspaceAction:^(NSString *action) {}];
    [viewer connectionTerminated:ML_ERROR_NO_VIDEO_FRAME];
    [self waitForExpectations:@[retry] timeout:2];
}

- (void)testEarlyEncoderTerminationRecoversWithoutClosingTheSession {
    TrunklineStream *engine = [TrunklineStream new];
    XCTestExpectation *retry = [self expectationWithDescription:@"Early stream ending reported as recoverable"];
    engine.retryableFailure = ^(NSString *message, BOOL videoStalled) {
        XCTAssertTrue(videoStalled);
        [retry fulfill];
    };
    UIViewController *viewer = [engine streamControllerWithConfig:[StreamConfiguration new]
                                                             close:^{ XCTFail(@"A retry is not an explicit close"); }
                                                   workspaceAction:^(NSString *action) {}];
    [viewer connectionTerminated:ML_ERROR_UNEXPECTED_EARLY_TERMINATION];
    [self waitForExpectations:@[retry] timeout:2];
    XCTAssertNil(viewer.presentedViewController);
}

- (void)testBriefBackgroundDoesNotEndTheDesktopViewer {
    __block BOOL ended = NO;
    TrunklineStream *engine = [TrunklineStream new];
    UIViewController *viewer = [engine streamControllerWithConfig:[StreamConfiguration new]
                                                             close:^{ ended = YES; } workspaceAction:^(NSString *action) {}];
    [viewer applicationDidEnterBackground:UIApplication.sharedApplication];
    XCTAssertFalse(ended);
}

- (void)testRepeatedStopKeepsLeaseUntilNativeShutdownCompletes {
    StreamManager *manager = [[StreamManager alloc] initWithConfig:[StreamConfiguration new] renderView:[UIView new] connectionCallbacks:nil];
    DelayedStopConnection *connection = [DelayedStopConnection new];
    [manager setValue:connection forKey:@"connection"];
    [manager stopStream];
    [manager stopStream];
    XCTestExpectation *check = [self expectationWithDescription:@"Shutdown completion releases the lease"];
    dispatch_async(dispatch_get_main_queue(), ^{
        XCTAssertFalse(TrunklineDesktopStreamAvailable());
        XCTAssertNotNil(connection.completion);
        connection.completion();
        XCTAssertTrue(TrunklineDesktopStreamAvailable());
        [check fulfill];
    });
    [self waitForExpectations:@[check] timeout:2];
}
- (void)testSecondWindowCannotReleaseTheFirstDesktopLease {
    XCTAssertTrue(TrunklineDesktopStreamAvailable());
    StreamManager *first = [[StreamManager alloc] initWithConfig:[StreamConfiguration new] renderView:[UIView new] connectionCallbacks:nil];
    StreamManager *second = [[StreamManager alloc] initWithConfig:[StreamConfiguration new] renderView:[UIView new] connectionCallbacks:nil];
    XCTAssertFalse(TrunklineDesktopStreamAvailable());
    [second stopStream];
    XCTestExpectation *check = [self expectationWithDescription:@"Only the owning stream can release the engine"];
    dispatch_async(dispatch_get_main_queue(), ^{
        XCTAssertFalse(TrunklineDesktopStreamAvailable());
        [first stopStream];
        dispatch_async(dispatch_get_main_queue(), ^{
            XCTAssertTrue(TrunklineDesktopStreamAvailable());
            [check fulfill];
        });
    });
    [self waitForExpectations:@[check] timeout:2];
}
@end
