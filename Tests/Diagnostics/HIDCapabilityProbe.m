#import <Foundation/Foundation.h>
#import <IOKit/hidsystem/IOHIDUserDevice.h>
#import <IOKit/hid/IOHIDKeys.h>

// Capability probe only. A vendor-defined, non-keyboard/non-mouse collection;
// no reports, input, driver installation, TCC edits or security changes.
int main(void) {
    @autoreleasepool {
        const uint8_t descriptor[] = {
            0x06, 0x00, 0xFF, // vendor usage page, not desktop/keyboard
            0x09, 0x01, 0xA1, 0x01,
            0x15, 0x00, 0x26, 0xFF, 0x00,
            0x75, 0x08, 0x95, 0x01, 0x09, 0x01, 0x81, 0x02, 0xC0
        };
        NSDictionary *properties = @{
            @kIOHIDReportDescriptorKey: [NSData dataWithBytes:descriptor length:sizeof(descriptor)],
            @kIOHIDProductKey: @"DeskLink capability probe (no input)",
            @kIOHIDVendorIDKey: @0xFFFF,
            @kIOHIDProductIDKey: @0x0001
        };
        IOHIDUserDeviceRef device = IOHIDUserDeviceCreateWithProperties(kCFAllocatorDefault,
            (__bridge CFDictionaryRef)properties, 0);
        printf("Virtual HID creation: %s. No reports sent.\n", device ? "accepted" : "denied (NULL)");
        if (device) CFRelease(device);
        return device ? 0 : 2;
    }
}
