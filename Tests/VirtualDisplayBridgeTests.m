// Ownership regression for the private-API bridge. Built WITHOUT ARC, against
// fake classes: never contacts WindowServer or creates a display, so it is safe
// to run during a live session. run-display-bridge.sh redirects the bridge's
// NSClassFromString to DSKTestClassFromString below.
#import "../DeskLink/Video/VirtualDisplayBridge.h"

static NSString *Refused; // Class whose initializer fails, as the OS may do.
static int Checks, Allocated, Deallocated, OverReleased;
static uint32_t PixelsWide, PixelsHigh, ModeWidth, ModeHeight, HighDensity;

// Keeps memory valid after the last release, so a dangling release is counted
// deterministically instead of depending on what the allocator does next.
@interface DSKFake : NSObject { int _references; }
@end
@implementation DSKFake
+ (instancetype)alloc { DSKFake *object = [super alloc]; object->_references = 1; ++Allocated; return object; }
- (instancetype)retain { ++_references; return self; }
- (oneway void)release {
    if (_references == 0) { ++OverReleased; return; }
    if (--_references == 0) ++Deallocated;
}
- (NSUInteger)retainCount { return (NSUInteger)_references; }
- (instancetype)finishInit {
    if (![NSStringFromClass([self class]) isEqualToString:Refused]) return self;
    [self release]; // Standard initializer contract: consume self, return nil.
    return nil;
}
- (instancetype)init { return [self finishInit]; }
@end

@interface DSKFakeDescriptor : DSKFake
@property(copy) NSString *name;
@property uint32_t maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@end
@implementation DSKFakeDescriptor
@end
@interface DSKFakeMode : DSKFake
@end
@implementation DSKFakeMode
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate { ModeWidth = width; ModeHeight = height; return [self finishInit]; }
@end
@interface DSKFakeSettings : DSKFake
@property uint32_t hiDPI;
@property(assign) NSArray *modes;
@end
@implementation DSKFakeSettings
@end
@interface DSKFakeDisplay : DSKFake
@end
@implementation DSKFakeDisplay
- (instancetype)initWithDescriptor:(DSKFakeDescriptor *)descriptor { PixelsWide = descriptor.maxPixelsWide; PixelsHigh = descriptor.maxPixelsHigh; return [self finishInit]; }
- (BOOL)applySettings:(DSKFakeSettings *)settings { HighDensity = settings.hiDPI; return YES; }
- (uint32_t)displayID { return 77; }
@end

Class DSKTestClassFromString(NSString *name) {
    NSDictionary<NSString *, Class> *fakes = @{
        @"CGVirtualDisplayDescriptor": [DSKFakeDescriptor class], @"CGVirtualDisplay": [DSKFakeDisplay class],
        @"CGVirtualDisplaySettings": [DSKFakeSettings class], @"CGVirtualDisplayMode": [DSKFakeMode class]
    };
    return fakes[name];
}

static void Check(BOOL condition, NSString *message) {
    printf("%s: %s\n", condition ? "PASS" : "FAIL", message.UTF8String);
    if (!condition) exit(1);
    ++Checks;
}

static void Exercise(NSString *refused, NSInteger expectedError) {
    Refused = refused; Allocated = Deallocated = OverReleased = 0;
    NSString *label = refused ?: @"nothing";
    @autoreleasepool {
        NSError *error = nil;
        DSKVirtualDisplayHandle *handle = [[DSKVirtualDisplayHandle alloc] initWithPixelWidth:2048 pixelHeight:1330
            refreshRate:120 highDensity:YES name:@"Test" error:&error];
        if (refused) {
            Check(handle == nil && error.code == expectedError,
                  [NSString stringWithFormat:@"%@ refused: reports error %ld instead of a display", label, (long)expectedError]);
        } else {
            Check(handle.isValid && handle.displayID == 77 && error == nil, @"Accepted display is returned");
            Check(OverReleased == 0 && Allocated - Deallocated >= 1, @"Accepted display stays alive while its handle exists");
            [handle invalidate];
        }
        [handle release];
    }
    Check(OverReleased == 0, [NSString stringWithFormat:@"%@ refused: no object is released after deallocation (%d)", label, OverReleased]);
    Check(Allocated == Deallocated, [NSString stringWithFormat:@"%@ refused: no leak (%d created, %d freed)", label, Allocated, Deallocated]);
}

static void CheckDensity(BOOL sharp, uint32_t wide, uint32_t high) {
    Refused = nil;
    DSKVirtualDisplayHandle *handle = [[DSKVirtualDisplayHandle alloc] initWithPixelWidth:2048 pixelHeight:1330
        refreshRate:120 highDensity:sharp name:@"Test" error:NULL];
    Check(PixelsWide == wide && PixelsHigh == high && ModeWidth == 2048 && ModeHeight == 1330 && HighDensity == 1,
          [NSString stringWithFormat:@"%@ monitor: same desktop size, room for %u x %u pixels", sharp ? @"Sharp" : @"Ordinary", wide, high]);
    [handle release];
}

int main(void) {
    CheckDensity(NO, 2048, 1330);
    CheckDensity(YES, 4096, 2660);
    Exercise(nil, 0);
    Exercise(@"DSKFakeDescriptor", 2);
    Exercise(@"DSKFakeDisplay", 3); // WindowServer refusal: the 2026-12-26 crash.
    Exercise(@"DSKFakeMode", 4);
    Exercise(@"DSKFakeSettings", 4);
    printf("PASS: %d virtual display bridge ownership checks; no real display.\n", Checks);
    return 0;
}
