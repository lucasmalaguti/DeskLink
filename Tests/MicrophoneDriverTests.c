#include "../AudioDriver/DeskLinkMicrophone.c"
#include <assert.h>
#include <stdio.h>
#include <unistd.h>

static int checks;
static void check(bool result, const char *message) {
    if (!result) { fprintf(stderr, "FAIL: %s\n", message); _exit(1); }
    ++checks; printf("PASS: %s\n", message);
}
int main(void) {
    check(DeskLinkMicrophone_Create(NULL, kAudioServerPlugInTypeUUID) == Driver, "HAL factory exposes the expected ABI");
    check(Initialize(Driver, NULL) == noErr, "Driver initializes without a service, network or physical microphone");
    AudioObjectPropertyAddress property = { kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0 };
    UInt32 size = 0;
    check(DataSize(Driver, Device, 0, &property, 0, NULL, &size) == noErr && size == 0, "Input-only device advertises NO output stream");
    property.mScope = kAudioObjectPropertyScopeInput;
    check(DataSize(Driver, Device, 0, &property, 0, NULL, &size) == noErr && size == 4, "Device advertises exactly one input stream");
    AudioStreamBasicDescription format = Format();
    check(format.mChannelsPerFrame == 1 && format.mSampleRate == 48000 && format.mBytesPerFrame == 4, "Microphone format is fixed 48 kHz Float32 mono");
    property.mScope = kAudioObjectPropertyScopeGlobal;
    property.mSelector = PCMProperty;
    UInt8 bytes[12 + 960 * 4] = {1, 1, 3, 192, 0, 0, 0, 0, 0, 0, 0, 1};
    float signal = 0.25f;
    for (int n = 0; n < 960; ++n) memcpy(bytes + 12 + n * 4, &signal, 4);
    CFDataRef packet = CFDataCreate(NULL, bytes, sizeof(bytes));
    check(Set(Driver, Device, getpid(), &property, 0, NULL, sizeof(packet), &packet) == noErr, "Custom Core Audio property accepts a bounded PCM packet");
    uint64_t first = WriteHead - 960;
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mInputTime.mSampleTime = first;
    float output[960] = {0};
    check(IO(Driver, Device, Stream, 1, kAudioServerPlugInIOOperationReadInput, 960, &cycle, output, NULL) == noErr
          && output[0] == 0.25f && output[959] == 0.25f, "Real-time input reads the transmitted samples at the device timeline");
    memset(output, 0, sizeof(output));
    IO(Driver, Device, Stream, 2, kAudioServerPlugInIOOperationReadInput, 960, &cycle, output, NULL);
    check(output[0] == 0.25f && output[959] == 0.25f, "A second app reads the same samples, not a consumed FIFO");
    cycle.mInputTime.mSampleTime = first + 960;
    IO(Driver, Device, Stream, 1, kAudioServerPlugInIOOperationReadInput, 960, &cycle, output, NULL);
    check(output[0] == 0 && output[959] == 0, "Missing samples produce silence, never old ring-buffer contents");
    CFRelease(packet);
    bytes[1] = 7;
    packet = CFDataCreate(NULL, bytes, sizeof(bytes));
    check(Set(Driver, Device, 0, &property, 0, NULL, sizeof(packet), &packet) != noErr, "Malformed packet flags are rejected");
    CFRelease(packet);
    bytes[1] = 1;
    uint32_t nanBits = 0x7fc00000;
    memcpy(bytes + 12, &nanBits, 4);
    packet = CFDataCreate(NULL, bytes, sizeof(bytes));
    check(Set(Driver, Device, 0, &property, 0, NULL, sizeof(packet), &packet) != noErr, "Nonfinite PCM cannot enter the audio graph");
    CFRelease(packet);
    // Fail silent even if the DeskLink process dies and cannot send Stop.
    atomic_store(&LastPacketHost, mach_absolute_time() - (uint64_t)(TicksPerFrame * Rate));
    cycle.mInputTime.mSampleTime = first;
    IO(Driver, Device, Stream, 1, kAudioServerPlugInIOOperationReadInput, 960, &cycle, output, NULL);
    check(output[0] == 0 && output[959] == 0, "A stale source is silent after 250 ms without app cooperation");
    UInt8 stop[12] = {1};
    packet = CFDataCreate(NULL, stop, sizeof(stop));
    check(Set(Driver, Device, 0, &property, 0, NULL, sizeof(packet), &packet) == noErr && atomic_load(&LastPacketHost) == 0,
          "Stop immediately invalidates the audio source");
    bool cleared = true;
    for (int n = 0; n < RingFrames; ++n) cleared = cleared && atomic_load(&Tags[n]) == 0;
    check(cleared, "Stop clears all pending time tags, preventing stale voice after immediate resume");
    CFRelease(packet);
    Float64 time; UInt64 host, seed;
    check(Timestamp(Driver, Device, 0, &time, &host, &seed) == noErr && fmod(time, RingFrames) == 0 && seed == 1,
          "HAL zero timestamp is aligned to the ring period");
    check(atomic_is_lock_free(&Tags[0]) && atomic_is_lock_free(&Samples[0]), "Real-time sample/tag atomics are lock-free on this architecture");
    printf("All %d HAL driver checks passed; driver NOT installed.\n", checks);
}
