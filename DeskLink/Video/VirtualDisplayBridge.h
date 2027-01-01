#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Small compatibility wrapper around the virtual-display classes shipped by CoreGraphics.
/// Keeping the dynamic calls here prevents private symbols from being linked into the app.
@interface DSKVirtualDisplayHandle : NSObject

@property(nonatomic, readonly) CGDirectDisplayID displayID;
@property(nonatomic, readonly, getter=isValid) BOOL valid;

- (nullable instancetype)initWithPixelWidth:(uint32_t)pixelWidth
                                pixelHeight:(uint32_t)pixelHeight
                                refreshRate:(double)refreshRate
                               highDensity:(BOOL)highDensity
                                      name:(NSString *)name
                                     error:(NSError * _Nullable * _Nullable)error;

- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
