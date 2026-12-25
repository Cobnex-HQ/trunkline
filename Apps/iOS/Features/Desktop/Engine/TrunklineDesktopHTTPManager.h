#import "HttpManager.h"

// Carries certificate changes separately from cancellation and HTTP failures.
static const NSInteger TrunklineDesktopCertificateChanged = -20001;

static inline BOOL TrunklineDesktopPairingWasRejected(NSInteger status) {
    return status == TrunklineDesktopCertificateChanged || status == 401 || status == 403;
}

@interface TrunklineDesktopHTTPManager : HttpManager
@property(nonatomic, copy) NSString *pairingName;
- (void)cancelPendingRequests;
@end
