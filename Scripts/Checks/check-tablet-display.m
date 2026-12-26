// Run from the repository root with the command in docs/DISPLAY-FEASIBILITY.md.
// This briefly adds a real display to the logged-in Mac. No physical mode changes.
#import "../../Apps/macOS/Features/Desktop/TabletDisplay.h"
#import <CoreGraphics/CoreGraphics.h>

// Query from a separate process like TrunklineDesktop, avoiding a stale
// WindowServer mode cache in the process that registered the display.
static BOOL checkMode(CGDirectDisplayID screen, uint32_t width, uint32_t height) {
    CGDirectDisplayID screens[32];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(32, screens, &count) != kCGErrorSuccess) return NO;
    BOOL present = NO;
    for (uint32_t i = 0; i < count; ++i) if (screens[i] == screen) present = YES;
    if (!width) return !present;
    if (!present) return NO;
    if (!CGDisplayIsActive(screen) || CGDisplayIsInMirrorSet(screen)) return NO;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(screen);
    if (!mode) return NO;
    BOOL matches = CGDisplayModeGetPixelWidth(mode) == width &&
        CGDisplayModeGetPixelHeight(mode) == height &&
        CGDisplayModeGetWidth(mode) == width / 2 &&
        CGDisplayModeGetHeight(mode) == height / 2;
    CGDisplayModeRelease(mode);
    return matches;
}

static BOOL waitForMode(CGDirectDisplayID screen, uint32_t width, uint32_t height) {
    for (int attempt = 0; attempt < 20; ++attempt) {
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.08]];
        NSTask *probe = [NSTask new];
        probe.executableURL = [NSBundle mainBundle].executableURL;
        probe.arguments = @[@(screen).stringValue, @(width).stringValue, @(height).stringValue];
        if (![probe launchAndReturnError:nil]) return NO;
        [probe waitUntilExit];
        if (!probe.terminationStatus) return YES;
    }
    return NO;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 4) return checkMode(atoi(argv[1]), atoi(argv[2]), atoi(argv[3])) ? 0 : 1;
        if (![TLTabletDisplay isSupported]) return 1;
        CGDirectDisplayID previous = 0;
        TLTabletDisplay *owner = nil;
        for (int i = 0; i < 2; i++) {
            uint32_t width = i ? 1512 : 2316, height = i ? 2316 : 1512;
            @autoreleasepool {
                TLTabletDisplay *next = [[TLTabletDisplay alloc] initWithWidth:width height:height];
                if (!next) return 2;
                if (!waitForMode(next.displayID, width, height)) return 3;
                printf("Active independent HiDPI display %u × %u\n", width, height);
                owner = next;
            }
            if (previous && !waitForMode(previous, 0, 0)) return 4;
            previous = owner.displayID;
        }
        owner = nil;
        if (!waitForMode(previous, 0, 0)) return 5;
        puts("Both temporary displays removed.");
    }
    return 0;
}
