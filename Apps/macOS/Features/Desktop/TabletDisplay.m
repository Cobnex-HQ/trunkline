#import "TabletDisplay.h"
#import <CoreGraphics/CoreGraphics.h>

#if DEBUG
// These runtime interfaces are undocumented. Keep them out of distributed builds.
@protocol TLDescriptor <NSObject>
@property(strong) NSString *name;
@property(strong) id queue;
@property uint32_t maxPixelsWide, maxPixelsHigh, serialNum, serialNumber, vendorID, productID;
@property CGSize sizeInMillimeters;
@end
@protocol TLMode <NSObject>
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate;
@end
@protocol TLSettings <NSObject>
@property uint32_t hiDPI;
@property(copy) NSArray *modes;
@end
@protocol TLDisplay <NSObject>
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property(readonly) uint32_t displayID;
@end
#endif

@implementation TLTabletDisplay {
#if DEBUG
    id<TLDisplay> _display;
#endif
}

+ (BOOL)isSupported {
#if DEBUG
    Class display = NSClassFromString(@"CGVirtualDisplay");
    return [display instancesRespondToSelector:@selector(initWithDescriptor:)] &&
        [display instancesRespondToSelector:@selector(applySettings:)] &&
        [display instancesRespondToSelector:@selector(displayID)] &&
        [NSClassFromString(@"CGVirtualDisplayDescriptor") instancesRespondToSelector:@selector(setSerialNumber:)] &&
        [NSClassFromString(@"CGVirtualDisplayMode") instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)] &&
        [NSClassFromString(@"CGVirtualDisplaySettings") instancesRespondToSelector:@selector(setHiDPI:)];
#else
    return NO;
#endif
}

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height {
#if DEBUG
    if (!(self = [super init]) || ![TLTabletDisplay isSupported]) return nil;
    @try {
        id<TLDescriptor> descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        descriptor.name = @"Trunkline iPad";
        descriptor.queue = dispatch_get_main_queue();
        descriptor.vendorID = 0x5452;
        descriptor.productID = 1;
        uint32_t serial = arc4random() | 1;
        descriptor.serialNum = serial;
        descriptor.serialNumber = serial;
        descriptor.maxPixelsWide = width;
        descriptor.maxPixelsHigh = height;
        descriptor.sizeInMillimeters = CGSizeMake(width * 25.4 / 220, height * 25.4 / 220);
        id<TLSettings> settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        settings.hiDPI = 1;
        id mode = [(id<TLMode>)[NSClassFromString(@"CGVirtualDisplayMode") alloc]
                   initWithWidth:width / 2 height:height / 2 refreshRate:60.0];
        if (!mode) return nil;
        settings.modes = @[mode];
        _display = [(id<TLDisplay>)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
        if (![_display applySettings:settings] || !_display.displayID) return nil;
        _displayID = _display.displayID;
        return self;
    } @catch (NSException *exception) {
        return nil;
    }
#else
    return nil;
#endif
}
@end
