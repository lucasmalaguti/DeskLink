#import "VirtualDisplayBridge.h"

#import <objc/message.h>
#import <objc/runtime.h>

// macOS recognizes a monitor, and remembers its place, by these numbers. Tests use
// another serial so that they never touch the monitor of a session in progress.
#ifndef DSK_VIRTUAL_DISPLAY_SERIAL
#define DSK_VIRTUAL_DISPLAY_SERIAL 0x0001
#endif

static NSString * const DSKVirtualDisplayErrorDomain = @"com.desklink.virtual-display";

// Initializers consume their receiver and return an owned object. ARC infers this
// from an init method's name, but not from a function pointer: without the
// attributes it releases the allocated object again after an initializer has
// already freed it and returned nil (e.g. WindowServer refusing a display).
#define DSK_INIT_RESULT __attribute__((ns_returns_retained))
#define DSK_INIT_SELF __attribute__((ns_consumed))
typedef DSK_INIT_RESULT id (*DSKObjectInitSend)(DSK_INIT_SELF id, SEL);
typedef DSK_INIT_RESULT id (*DSKObjectArgumentInitSend)(DSK_INIT_SELF id, SEL, id);
typedef DSK_INIT_RESULT id (*DSKModeInitSend)(DSK_INIT_SELF id, SEL, uint32_t, uint32_t, double);
typedef void (*DSKObjectSetterSend)(id, SEL, id);
typedef void (*DSKUInt32SetterSend)(id, SEL, uint32_t);
typedef void (*DSKCGSizeSetterSend)(id, SEL, CGSize);
typedef BOOL (*DSKBoolObjectSend)(id, SEL, id);
typedef uint32_t (*DSKUInt32GetterSend)(id, SEL);

static NSError *DSKMakeVirtualDisplayError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:DSKVirtualDisplayErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

@implementation DSKVirtualDisplayHandle {
    id _virtualDisplay;
    CGDirectDisplayID _displayID;
}

- (nullable instancetype)initWithPixelWidth:(uint32_t)pixelWidth
                                pixelHeight:(uint32_t)pixelHeight
                                refreshRate:(double)refreshRate
                                highDensity:(BOOL)highDensity
                                       name:(NSString *)name
                                      error:(NSError * _Nullable __autoreleasing *)error {
    self = [super init];
    if (!self) {
        return nil;
    }

    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!descriptorClass || !displayClass || !settingsClass || !modeClass) {
        if (error) {
            *error = DSKMakeVirtualDisplayError(
                1,
                @"This version of macOS doesn't support virtual displays."
            );
        }
        return nil;
    }

    id descriptor = ((DSKObjectInitSend)objc_msgSend)(
        [descriptorClass alloc],
        sel_registerName("init")
    );
    if (!descriptor) {
        if (error) {
            *error = DSKMakeVirtualDisplayError(2, @"The display description couldn't be created.");
        }
        return nil;
    }

    // The mode is given in points. macOS offers it with twice the pixels only when the
    // monitor can hold them; otherwise it stays at one pixel per point.
    uint32_t scale = highDensity ? 2 : 1;
    ((DSKObjectSetterSend)objc_msgSend)(
        descriptor,
        sel_registerName("setName:"),
        name
    );
    ((DSKUInt32SetterSend)objc_msgSend)(
        descriptor,
        sel_registerName("setMaxPixelsWide:"),
        pixelWidth * scale
    );
    ((DSKUInt32SetterSend)objc_msgSend)(
        descriptor,
        sel_registerName("setMaxPixelsHigh:"),
        pixelHeight * scale
    );

    // Approximate a 13-inch 16:10 companion panel. Pixel dimensions remain authoritative.
    CGFloat millimetersWide = 286.0;
    CGFloat millimetersHigh = millimetersWide * ((CGFloat)pixelHeight / (CGFloat)pixelWidth);
    ((DSKCGSizeSetterSend)objc_msgSend)(
        descriptor,
        sel_registerName("setSizeInMillimeters:"),
        CGSizeMake(millimetersWide, millimetersHigh)
    );
    ((DSKUInt32SetterSend)objc_msgSend)(
        descriptor,
        sel_registerName("setVendorID:"),
        0x4453
    );
    ((DSKUInt32SetterSend)objc_msgSend)(
        descriptor,
        sel_registerName("setProductID:"),
        0x4C4B
    );
    ((DSKUInt32SetterSend)objc_msgSend)(
        descriptor,
        sel_registerName("setSerialNum:"),
        DSK_VIRTUAL_DISPLAY_SERIAL
    );

    id display = ((DSKObjectArgumentInitSend)objc_msgSend)(
        [displayClass alloc],
        sel_registerName("initWithDescriptor:"),
        descriptor
    );
    if (!display) {
        if (error) {
            *error = DSKMakeVirtualDisplayError(3, @"macOS refused the virtual display.");
        }
        return nil;
    }

    id mode = ((DSKModeInitSend)objc_msgSend)(
        [modeClass alloc],
        sel_registerName("initWithWidth:height:refreshRate:"),
        pixelWidth,
        pixelHeight,
        refreshRate
    );
    id settings = ((DSKObjectInitSend)objc_msgSend)(
        [settingsClass alloc],
        sel_registerName("init")
    );
    if (!mode || !settings) {
        if (error) {
            *error = DSKMakeVirtualDisplayError(4, @"The requested display mode couldn't be created.");
        }
        return nil;
    }

    ((DSKUInt32SetterSend)objc_msgSend)(
        settings,
        sel_registerName("setHiDPI:"),
        1
    );
    ((DSKObjectSetterSend)objc_msgSend)(
        settings,
        sel_registerName("setModes:"),
        @[mode]
    );

    BOOL applied = ((DSKBoolObjectSend)objc_msgSend)(
        display,
        sel_registerName("applySettings:"),
        settings
    );
    if (!applied) {
        if (error) {
            *error = DSKMakeVirtualDisplayError(5, @"macOS refused the virtual display's resolution.");
        }
        return nil;
    }

    uint32_t displayID = ((DSKUInt32GetterSend)objc_msgSend)(
        display,
        sel_registerName("displayID")
    );
    if (displayID == 0 || displayID == UINT32_MAX) {
        if (error) {
            *error = DSKMakeVirtualDisplayError(6, @"The virtual display didn't receive a valid identifier.");
        }
        return nil;
    }

    _virtualDisplay = display;
    _displayID = displayID;
    return self;
}

- (CGDirectDisplayID)displayID {
    return _displayID;
}

- (BOOL)isValid {
    return _virtualDisplay != nil && _displayID != 0;
}

- (void)invalidate {
    _virtualDisplay = nil;
    _displayID = 0;
}

- (void)dealloc {
    [self invalidate];
}

@end
