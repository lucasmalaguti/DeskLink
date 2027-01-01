// DeskLink's input-only AudioServerPlugIn. No kernel extension, network,
// physical microphone access, filesystem IPC, or real-time allocations.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <pthread.h>
#include <string.h>

enum { Plugin = kAudioObjectPlugInObject, Device = 2, Stream = 3,
       PCMProperty = 'dlmc', RingFrames = 16384, Rate = 48000, LeadFrames = 1920 };
static AudioServerPlugInDriverInterface Interface;
static AudioServerPlugInDriverInterface *InterfacePointer = &Interface;
static AudioServerPlugInDriverRef Driver = &InterfacePointer;
static AudioServerPlugInHostRef Host;
static _Atomic uint32_t References = 1, Running;
static _Atomic bool StreamActive = true;
static _Atomic uint64_t LastPacketHost, Anchor;
static _Atomic uint64_t Tags[RingFrames];
static _Atomic uint32_t Samples[RingFrames];
static pthread_mutex_t WriterMutex = PTHREAD_MUTEX_INITIALIZER;
static double TicksPerFrame;
static uint64_t WriteHead, LastSequence;

static AudioStreamBasicDescription Format(void) {
    return (AudioStreamBasicDescription){ .mSampleRate = Rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked, .mBytesPerPacket = 4,
        .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32 };
}
static uint64_t NowFrame(void) { return (uint64_t)((mach_absolute_time() - atomic_load(&Anchor)) / TicksPerFrame); }
static bool Object(AudioObjectID object) { return object == Plugin || object == Device || object == Stream; }
static OSStatus Copy(const void *source, UInt32 size, UInt32 capacity, UInt32 *written, void *destination) {
    if (!written || (size && !destination)) return kAudioHardwareIllegalOperationError;
    if (capacity < size) return kAudioHardwareBadPropertySizeError;
    if (size) memcpy(destination, source, size);
    *written = size;
    return noErr;
}
static OSStatus Number(UInt32 value, UInt32 capacity, UInt32 *written, void *destination) {
    return Copy(&value, sizeof(value), capacity, written, destination);
}
static OSStatus String(CFStringRef value, UInt32 capacity, UInt32 *written, void *destination) {
    if (capacity < sizeof(value)) return kAudioHardwareBadPropertySizeError;
    CFRetain(value);
    return Copy(&value, sizeof(value), capacity, written, destination);
}
static HRESULT Query(void *driver, REFIID uuid, LPVOID *result) {
    if (driver != Driver || !result) return E_POINTER;
    *result = NULL;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    bool supported = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!supported) return E_NOINTERFACE;
    atomic_fetch_add(&References, 1); *result = Driver; return S_OK;
}
static ULONG AddRef(void *driver) { return driver == Driver ? atomic_fetch_add(&References, 1) + 1 : 0; }
static ULONG Release(void *driver) {
    if (driver != Driver) return 0;
    uint32_t value = atomic_load(&References);
    while (value && !atomic_compare_exchange_weak(&References, &value, value - 1)) {}
    return value ? value - 1 : 0;
}
static OSStatus Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    if (driver != Driver) return kAudioHardwareBadObjectError;
    Host = host;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    TicksPerFrame = (1.0e9 * timebase.denom / timebase.numer) / Rate;
    atomic_store(&Anchor, mach_absolute_time());
    atomic_store(&LastPacketHost, 0);
    return noErr;
}
static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef p, const AudioServerPlugInClientInfo *c, AudioObjectID *o) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID o) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus Client(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo *c) {
    return d == Driver && o == Device ? noErr : kAudioHardwareBadObjectError;
}
static OSStatus Configuration(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 action, void *info) {
    return kAudioHardwareUnsupportedOperationError;
}

static Boolean Has(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid, const AudioObjectPropertyAddress *a) {
    if (driver != Driver || !Object(object) || !a || a->mElement != kAudioObjectPropertyElementMain) return false;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner: case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer: case kAudioObjectPropertyOwnedObjects: return true;
    }
    if (object == Plugin) switch (a->mSelector) {
        case kAudioPlugInPropertyBundleID: case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice: case kAudioPlugInPropertyResourceBundle:
        case kAudioPlugInPropertyBoxList: return true;
    }
    if (object == Device) switch (a->mSelector) {
        case kAudioObjectPropertyCustomPropertyInfoList: case PCMProperty:
        case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType: case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain: case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning: case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams: case kAudioObjectPropertyControlList:
        case kAudioDevicePropertySafetyOffset: case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates: case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod: case kAudioDevicePropertyPreferredChannelLayout: return true;
    }
    if (object == Stream) switch (a->mSelector) {
        case kAudioStreamPropertyIsActive: case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType: case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency: case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: return true;
    }
    return false;
}
static OSStatus Settable(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a, Boolean *settable) {
    if (!settable || !Has(d, o, p, a)) return kAudioHardwareUnknownPropertyError;
    *settable = (o == Device && (a->mSelector == PCMProperty || a->mSelector == kAudioDevicePropertyNominalSampleRate))
        || (o == Stream && (a->mSelector == kAudioStreamPropertyIsActive
            || a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat));
    return noErr;
}
static OSStatus DataSize(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a,
                     UInt32 qSize, const void *q, UInt32 *size) {
    if (!size || !Has(d, o, p, a)) return kAudioHardwareUnknownPropertyError;
    *size = sizeof(UInt32);
    switch (a->mSelector) {
        case kAudioObjectPropertyName: case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyBundleID: case kAudioPlugInPropertyResourceBundle:
        case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID:
        case PCMProperty: *size = sizeof(CFTypeRef); break;
        case kAudioObjectPropertyOwnedObjects:
            *size = o == Stream || (o == Device && a->mScope == kAudioObjectPropertyScopeOutput) ? 0 : sizeof(AudioObjectID); break;
        case kAudioPlugInPropertyBoxList: case kAudioObjectPropertyControlList: *size = 0; break;
        case kAudioDevicePropertyStreams: *size = a->mScope == kAudioObjectPropertyScopeOutput ? 0 : sizeof(AudioObjectID); break;
        case kAudioDevicePropertyNominalSampleRate: *size = sizeof(Float64); break;
        case kAudioDevicePropertyAvailableNominalSampleRates: *size = sizeof(AudioValueRange); break;
        case kAudioDevicePropertyPreferredChannelLayout: *size = offsetof(AudioChannelLayout, mChannelDescriptions); break;
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: *size = sizeof(AudioStreamBasicDescription); break;
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats:
            *size = sizeof(AudioStreamRangedDescription); break;
        case kAudioObjectPropertyCustomPropertyInfoList: *size = sizeof(AudioServerPlugInCustomPropertyInfo); break;
    }
    return noErr;
}
static OSStatus Get(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a,
                    UInt32 qSize, const void *q, UInt32 capacity, UInt32 *written, void *data) {
    if (!Has(d, o, p, a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: return Number(kAudioObjectClassID, capacity, written, data);
        case kAudioObjectPropertyClass: return Number(o == Plugin ? kAudioPlugInClassID : o == Device ? kAudioDeviceClassID : kAudioStreamClassID, capacity, written, data);
        case kAudioObjectPropertyOwner: return Number(o == Plugin ? kAudioObjectUnknown : o == Device ? Plugin : Device, capacity, written, data);
        case kAudioObjectPropertyName: return String(CFSTR("DeskLink Microphone"), capacity, written, data);
        case kAudioObjectPropertyManufacturer: return String(CFSTR("DeskLink"), capacity, written, data);
        case kAudioPlugInPropertyBundleID: return String(CFSTR("com.desklink.microphone.driver"), capacity, written, data);
        case kAudioPlugInPropertyResourceBundle: return String(CFSTR(""), capacity, written, data);
        case kAudioDevicePropertyDeviceUID: return String(CFSTR("com.desklink.microphone.input.v1"), capacity, written, data);
        case kAudioDevicePropertyModelUID: return String(CFSTR("com.desklink.microphone.model.v1"), capacity, written, data);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            UInt32 result = kAudioObjectUnknown;
            if (qSize == sizeof(CFStringRef) && q && CFEqual(*(CFStringRef *)q, CFSTR("com.desklink.microphone.input.v1"))) result = Device;
            return Number(result, capacity, written, data);
        }
        case kAudioPlugInPropertyDeviceList: return Number(Device, capacity, written, data);
        case kAudioDevicePropertyRelatedDevices: return Number(Device, capacity, written, data);
        case kAudioObjectPropertyOwnedObjects:
            if (o == Plugin) return Number(Device, capacity, written, data);
            if (o == Device && a->mScope != kAudioObjectPropertyScopeOutput) return Number(Stream, capacity, written, data);
            return Copy(NULL, 0, capacity, written, data);
        case kAudioDevicePropertyStreams:
            return a->mScope == kAudioObjectPropertyScopeOutput ? Copy(NULL, 0, capacity, written, data) : Number(Stream, capacity, written, data);
        case kAudioPlugInPropertyBoxList: case kAudioObjectPropertyControlList: return Copy(NULL, 0, capacity, written, data);
        case kAudioDevicePropertyTransportType: return Number(kAudioDeviceTransportTypeVirtual, capacity, written, data);
        case kAudioDevicePropertyDeviceIsAlive: return Number(1, capacity, written, data);
        case kAudioDevicePropertyDeviceIsRunning: return Number(atomic_load(&Running) > 0, capacity, written, data);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: return Number(a->mScope == kAudioObjectPropertyScopeInput, capacity, written, data);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden: case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyLatency: return Number(0, capacity, written, data);
        case kAudioDevicePropertyZeroTimeStampPeriod: return Number(RingFrames, capacity, written, data);
        case kAudioDevicePropertyNominalSampleRate: { Float64 rate = Rate; return Copy(&rate, sizeof(rate), capacity, written, data); }
        case kAudioDevicePropertyAvailableNominalSampleRates: { AudioValueRange range = {Rate, Rate}; return Copy(&range, sizeof(range), capacity, written, data); }
        case kAudioDevicePropertyPreferredChannelLayout: {
            AudioChannelLayout layout = { .mChannelLayoutTag = kAudioChannelLayoutTag_Mono };
            return Copy(&layout, offsetof(AudioChannelLayout, mChannelDescriptions), capacity, written, data);
        }
        case kAudioStreamPropertyIsActive: return Number(atomic_load(&StreamActive), capacity, written, data);
        case kAudioStreamPropertyDirection: return Number(1, capacity, written, data);
        case kAudioStreamPropertyTerminalType: return Number(kAudioStreamTerminalTypeMicrophone, capacity, written, data);
        case kAudioStreamPropertyStartingChannel: return Number(1, capacity, written, data);
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: {
            AudioStreamBasicDescription format = Format(); return Copy(&format, sizeof(format), capacity, written, data);
        }
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription format = { Format(), {Rate, Rate} }; return Copy(&format, sizeof(format), capacity, written, data);
        }
        case kAudioObjectPropertyCustomPropertyInfoList: {
            AudioServerPlugInCustomPropertyInfo info = { PCMProperty, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                kAudioServerPlugInCustomPropertyDataTypeNone };
            return Copy(&info, sizeof(info), capacity, written, data);
        }
        case PCMProperty: {
            // Status/protocol marker only. Never expose audio history via properties.
            CFDataRef status = CFDataCreate(NULL, (const UInt8 *)"DLM1", 4);
            OSStatus result = Copy(&status, sizeof(status), capacity, written, data);
            if (result) CFRelease(status);
            return result;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}
static OSStatus Set(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a,
                    UInt32 qSize, const void *q, UInt32 size, const void *data) {
    Boolean settable = false;
    if (Settable(d, o, p, a, &settable) || !settable || !data) return kAudioHardwareUnknownPropertyError;
    if (o == Device && a->mSelector == PCMProperty) {
        if (size != sizeof(CFDataRef)) return kAudioHardwareBadPropertySizeError;
        CFDataRef value = *(CFDataRef *)data;
        if (!value || CFGetTypeID(value) != CFDataGetTypeID()) return kAudioHardwareIllegalOperationError;
        CFIndex length = CFDataGetLength(value);
        const UInt8 *bytes = CFDataGetBytePtr(value);
        if (length < 12 || bytes[0] != 1) return kAudioHardwareBadPropertySizeError;
        uint32_t frames = ((uint32_t)bytes[2] << 8) | bytes[3];
        if (frames > 960 || length != 12 + frames * 4 || bytes[1] != (frames ? 1 : 0)) return kAudioHardwareBadPropertySizeError;
        uint64_t sequence = 0;
        for (int n = 4; n < 12; ++n) sequence = (sequence << 8) | bytes[n];
        // Validate everything before admitting any samples.
        for (uint32_t n = 0; n < frames; ++n) {
            uint32_t bits; float value;
            memcpy(&bits, bytes + 12 + n * 4, 4); bits = CFSwapInt32LittleToHost(bits); memcpy(&value, &bits, 4);
            if (!isfinite(value) || fabsf(value) > 1.0f) return kAudioHardwareIllegalOperationError;
        }
        pthread_mutex_lock(&WriterMutex); // Never taken by the real-time reader.
        uint64_t hostTime = mach_absolute_time();
        if (!frames) {
            atomic_store_explicit(&LastPacketHost, 0, memory_order_release);
            for (uint32_t n = 0; n < RingFrames; ++n) atomic_store_explicit(&Tags[n], 0, memory_order_release);
            WriteHead = 0; LastSequence = 0;
        } else {
            uint64_t current = NowFrame();
            uint64_t previousHost = atomic_load(&LastPacketHost);
            if (!previousHost || hostTime - previousHost > (uint64_t)(TicksPerFrame * Rate / 4)
                || sequence <= LastSequence || WriteHead < current + 480 || WriteHead > current + 4800)
                WriteHead = current + LeadFrames;
            for (uint32_t n = 0; n < frames; ++n) {
                uint32_t bits; memcpy(&bits, bytes + 12 + n * 4, 4); bits = CFSwapInt32LittleToHost(bits);
                uint64_t index = WriteHead % RingFrames;
                atomic_store_explicit(&Samples[index], bits, memory_order_relaxed);
                atomic_store_explicit(&Tags[index], WriteHead + 1, memory_order_release);
                ++WriteHead;
            }
            LastSequence = sequence;
            atomic_store_explicit(&LastPacketHost, hostTime, memory_order_release);
        }
        pthread_mutex_unlock(&WriterMutex);
        return noErr;
    }
    if (o == Device) return size == sizeof(Float64) && *(Float64 *)data == Rate ? noErr : kAudioDeviceUnsupportedFormatError;
    if (a->mSelector == kAudioStreamPropertyIsActive) {
        if (size != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        atomic_store(&StreamActive, *(UInt32 *)data != 0);
        if (Host) Host->PropertiesChanged(Host, Stream, 1, a);
        return noErr;
    }
    if (size != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
    AudioStreamBasicDescription expected = Format(), requested = *(AudioStreamBasicDescription *)data;
    return requested.mSampleRate == expected.mSampleRate && requested.mFormatID == expected.mFormatID
        && requested.mFormatFlags == expected.mFormatFlags && requested.mBytesPerFrame == 4
        && requested.mChannelsPerFrame == 1 && requested.mBitsPerChannel == 32
        && requested.mFramesPerPacket == 1 && requested.mBytesPerPacket == 4 ? noErr : kAudioDeviceUnsupportedFormatError;
}
static OSStatus Start(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    if (d != Driver || o != Device) return kAudioHardwareBadObjectError;
    atomic_fetch_add(&Running, 1); return noErr;
}
static OSStatus Stop(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    if (d != Driver || o != Device) return kAudioHardwareBadObjectError;
    uint32_t count = atomic_load(&Running);
    while (count && !atomic_compare_exchange_weak(&Running, &count, count - 1)) {}
    return noErr;
}
static OSStatus Timestamp(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 c, Float64 *sample, UInt64 *host, UInt64 *seed) {
    if (d != Driver || o != Device || !sample || !host || !seed) return kAudioHardwareBadObjectError;
    uint64_t frame = NowFrame() / RingFrames * RingFrames;
    *sample = (Float64)frame; *host = atomic_load(&Anchor) + (UInt64)(frame * TicksPerFrame); *seed = 1;
    return noErr;
}
static OSStatus WillIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 c, UInt32 operation, Boolean *will, Boolean *inPlace) {
    if (d != Driver || o != Device || !will || !inPlace) return kAudioHardwareBadObjectError;
    *will = operation == kAudioServerPlugInIOOperationReadInput; *inPlace = true; return noErr;
}
static OSStatus BeginEnd(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 c, UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    return d == Driver && o == Device ? noErr : kAudioHardwareBadObjectError;
}
static OSStatus IO(AudioServerPlugInDriverRef d, AudioObjectID o, AudioObjectID stream, UInt32 c, UInt32 operation,
                   UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, void *data, void *secondary) {
    if (d != Driver || o != Device || stream != Stream || !data || !cycle || frames > RingFrames) return kAudioHardwareBadObjectError;
    if (operation != kAudioServerPlugInIOOperationReadInput) return noErr;
    memset(data, 0, frames * sizeof(float));
    uint64_t packetTime = atomic_load_explicit(&LastPacketHost, memory_order_acquire);
    if (!atomic_load(&StreamActive) || !packetTime || mach_absolute_time() - packetTime > (uint64_t)(TicksPerFrame * Rate / 4)) return noErr;
    double start = cycle->mInputTime.mSampleTime;
    if (!isfinite(start) || start < 0 || start > (double)UINT64_MAX - RingFrames) return noErr;
    for (uint32_t n = 0; n < frames; ++n) {
        uint64_t frame = (uint64_t)start + n, index = frame % RingFrames;
        if (atomic_load_explicit(&Tags[index], memory_order_acquire) != frame + 1) continue;
        uint32_t bits = atomic_load_explicit(&Samples[index], memory_order_relaxed);
        if (atomic_load_explicit(&Tags[index], memory_order_acquire) == frame + 1) memcpy((float *)data + n, &bits, 4);
    }
    return noErr;
}
static AudioServerPlugInDriverInterface Interface = { NULL, Query, AddRef, Release, Initialize,
    CreateDevice, DestroyDevice, Client, Client, Configuration, Configuration, Has, Settable, DataSize, Get, Set,
    Start, Stop, Timestamp, WillIO, BeginEnd, IO, BeginEnd };

__attribute__((visibility("default")))
void *DeskLinkMicrophone_Create(CFAllocatorRef allocator, CFUUIDRef type) {
    return type && CFEqual(type, kAudioServerPlugInTypeUUID) ? Driver : NULL;
}
