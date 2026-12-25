#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// A session owns the display. Releasing the last reference detaches it.
@interface TLTabletDisplay : NSObject
+ (BOOL)isSupported;
@property(nonatomic, readonly) uint32_t displayID;
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height;
- (instancetype)init NS_UNAVAILABLE;
@end
NS_ASSUME_NONNULL_END
