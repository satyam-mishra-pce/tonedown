// Loads the built ToneDown driver in-process with a fake host and exercises it
// the way coreaudiod would, so mistakes show up here (under ASan/UBSan) rather
// than inside the system audio service.
//
//   scripts/build-driver.sh --test

#include <CoreAudio/AudioServerPlugIn.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static AudioServerPlugInDriverRef gDriver;
static int gFailures = 0;
static int gDeviceListChanges = 0;
static int gConfigChanges = 0;

/// How the fake host answers configuration change requests.
enum { HOST_SYNC, HOST_REFUSE, HOST_DEFER };
static int gHostMode = HOST_SYNC;
static UInt64 gDeferred[8];
static int gDeferredCount = 0;

#define CHECK(cond, ...)                                                                                               \
    do {                                                                                                               \
        if (!(cond)) {                                                                                                 \
            gFailures++;                                                                                               \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                                       \
            fprintf(stderr, __VA_ARGS__);                                                                              \
            fprintf(stderr, "\n");                                                                                     \
        }                                                                                                              \
    } while (0)

// MARK: Fake host

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef host, AudioObjectID object, UInt32 count,
                                       const AudioObjectPropertyAddress *addresses) {
    (void)host;
    for (UInt32 i = 0; i < count; i++) {
        if (object == kAudioObjectPlugInObject && addresses[i].mSelector == kAudioPlugInPropertyDeviceList) {
            gDeviceListChanges++;
        }
    }
    return 0;
}

static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *out) {
    (void)host; (void)key;
    *out = NULL;
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef data) {
    (void)host; (void)key; (void)data;
    return 0;
}

static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef host, CFStringRef key) {
    (void)host; (void)key;
    return 0;
}

static OSStatus Host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef host, AudioObjectID device,
                                                      UInt64 action, void *info) {
    (void)host;
    gConfigChanges++;
    switch (gHostMode) {
    case HOST_REFUSE:
        return kAudioHardwareIllegalOperationError;
    case HOST_DEFER:
        if (gDeferredCount < 8) gDeferred[gDeferredCount++] = action;
        return 0;
    default:
        // Doing it synchronously also checks for lock re-entrancy.
        return (*gDriver)->PerformDeviceConfigurationChange(gDriver, device, action, info);
    }
}

/// Performs (or aborts) the changes a deferring host queued.
static void FinishDeferred(bool perform) {
    for (int i = 0; i < gDeferredCount; i++) {
        if (perform) (*gDriver)->PerformDeviceConfigurationChange(gDriver, 2, gDeferred[i], NULL);
        else (*gDriver)->AbortDeviceConfigurationChange(gDriver, 2, gDeferred[i], NULL);
    }
    gDeferredCount = 0;
}

static AudioServerPlugInHostInterface gHostInterface = {
    Host_PropertiesChanged, Host_CopyFromStorage, Host_WriteToStorage, Host_DeleteFromStorage,
    Host_RequestDeviceConfigurationChange,
};

// MARK: Helpers

static AudioObjectPropertyAddress Addr(AudioObjectPropertySelector s, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = {s, scope, kAudioObjectPropertyElementMain};
    return a;
}

static UInt32 GetU32(AudioObjectID object, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = Addr(selector, scope);
    UInt32 value = 0xdeadbeef, size = 0;
    OSStatus s = (*gDriver)->GetPropertyData(gDriver, object, 0, &a, 0, NULL, sizeof value, &size, &value);
    CHECK(s == 0 && size == sizeof value, "GetU32 obj %u sel %.4s status %d", object, (char *)&selector, (int)s);
    return value;
}

static Float64 GetF64(AudioObjectID object, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress a = Addr(selector, kAudioObjectPropertyScopeGlobal);
    Float64 value = -1;
    UInt32 size = 0;
    OSStatus s = (*gDriver)->GetPropertyData(gDriver, object, 0, &a, 0, NULL, sizeof value, &size, &value);
    CHECK(s == 0, "GetF64 status %d", (int)s);
    return value;
}

static Float32 GetF32(AudioObjectID object, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress a = Addr(selector, kAudioObjectPropertyScopeGlobal);
    Float32 value = -1;
    UInt32 size = 0;
    OSStatus s = (*gDriver)->GetPropertyData(gDriver, object, 0, &a, 0, NULL, sizeof value, &size, &value);
    CHECK(s == 0, "GetF32 status %d", (int)s);
    return value;
}

static UInt32 DeviceCount(void) {
    AudioObjectPropertyAddress a = Addr(kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    (*gDriver)->GetPropertyDataSize(gDriver, kAudioObjectPlugInObject, 0, &a, 0, NULL, &size);
    AudioObjectID ids[4] = {0};
    UInt32 got = 0;
    (*gDriver)->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &a, 0, NULL, sizeof ids, &got, ids);
    CHECK(got == size, "device list size mismatch %u vs %u", got, size);
    return got / sizeof(AudioObjectID);
}

static void SetConfig(int active, int latency, double timeout) {
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                            &kCFTypeDictionaryValueCallBacks);
    if (active >= 0) CFDictionarySetValue(dict, CFSTR("active"), active ? kCFBooleanTrue : kCFBooleanFalse);
    if (latency >= 0) {
        CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &latency);
        CFDictionarySetValue(dict, CFSTR("latency"), n);
        CFRelease(n);
    }
    if (timeout > 0) {
        CFNumberRef n = CFNumberCreate(NULL, kCFNumberDoubleType, &timeout);
        CFDictionarySetValue(dict, CFSTR("timeout"), n);
        CFRelease(n);
    }
    AudioObjectPropertyAddress a = Addr('tdcf', kAudioObjectPropertyScopeGlobal);
    CFPropertyListRef plist = dict;
    OSStatus s = (*gDriver)->SetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &a, 0, NULL, sizeof plist, &plist);
    CHECK(s == 0, "set config status %d", (int)s);
    CFRelease(dict);
}

/// Reads every property the object claims to have, in every scope, the way
/// the HAL does when it builds its view of a device.
static void Walk(AudioObjectID object, const char *name) {
    static const AudioObjectPropertySelector selectors[] = {
        kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner,
        kAudioObjectPropertyName, kAudioObjectPropertyManufacturer, kAudioObjectPropertyOwnedObjects,
        kAudioObjectPropertyCustomPropertyInfoList, kAudioPlugInPropertyBoxList, kAudioPlugInPropertyDeviceList,
        kAudioPlugInPropertyResourceBundle, kAudioPlugInPropertyTranslateUIDToBox,
        kAudioDevicePropertyDeviceUID, kAudioDevicePropertyModelUID, kAudioDevicePropertyTransportType,
        kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyClockDomain, kAudioDevicePropertyDeviceIsAlive,
        kAudioDevicePropertyDeviceIsRunning, kAudioDevicePropertyDeviceCanBeDefaultDevice,
        kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioDevicePropertyLatency, kAudioDevicePropertyStreams,
        kAudioObjectPropertyControlList, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyNominalSampleRate,
        kAudioDevicePropertyAvailableNominalSampleRates, kAudioDevicePropertyIsHidden,
        kAudioDevicePropertyPreferredChannelsForStereo, kAudioDevicePropertyPreferredChannelLayout,
        kAudioDevicePropertyZeroTimeStampPeriod, kAudioDevicePropertyClockIsStable,
        kAudioDevicePropertyConfigurationApplication, kAudioDevicePropertyIcon, kAudioStreamPropertyIsActive,
        kAudioStreamPropertyDirection, kAudioStreamPropertyTerminalType, kAudioStreamPropertyStartingChannel,
        kAudioStreamPropertyLatency, kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat,
        kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyAvailablePhysicalFormats,
        kAudioControlPropertyScope, kAudioControlPropertyElement, kAudioLevelControlPropertyScalarValue,
        kAudioLevelControlPropertyDecibelValue, kAudioLevelControlPropertyDecibelRange,
        kAudioBooleanControlPropertyValue, 'tdcf',
    };
    static const AudioObjectPropertyScope scopes[] = {kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyScopeInput,
                                                      kAudioObjectPropertyScopeOutput};
    int seen = 0;
    for (size_t i = 0; i < sizeof selectors / sizeof selectors[0]; i++) {
        for (size_t j = 0; j < 3; j++) {
            AudioObjectPropertyAddress a = Addr(selectors[i], scopes[j]);
            if (!(*gDriver)->HasProperty(gDriver, object, 0, &a)) continue;
            Boolean settable = 2;
            OSStatus s = (*gDriver)->IsPropertySettable(gDriver, object, 0, &a, &settable);
            CHECK(s == 0 && settable <= 1, "%s %.4s settable status %d", name, (char *)&selectors[i], (int)s);
            UInt32 size = 0xffffffff;
            s = (*gDriver)->GetPropertyDataSize(gDriver, object, 0, &a, 0, NULL, &size);
            CHECK(s == 0 && size < 4096, "%s %.4s size status %d size %u", name, (char *)&selectors[i], (int)s, size);
            if (s != 0) continue;
            void *buffer = calloc(1, size ? size : 1);
            UInt32 got = 0;
            s = (*gDriver)->GetPropertyData(gDriver, object, 0, &a, 0, NULL, size, &got, buffer);
            CHECK(s == 0 && got == size, "%s %.4s get status %d got %u want %u", name, (char *)&selectors[i], (int)s,
                  got, size);
            if (s == 0 && got == sizeof(void *) &&
                (selectors[i] == kAudioObjectPropertyName || selectors[i] == kAudioObjectPropertyManufacturer ||
                 selectors[i] == kAudioDevicePropertyDeviceUID || selectors[i] == kAudioDevicePropertyModelUID ||
                 selectors[i] == kAudioPlugInPropertyResourceBundle ||
                 selectors[i] == kAudioDevicePropertyConfigurationApplication || selectors[i] == 'tdcf')) {
                CFTypeRef value = *(CFTypeRef *)buffer;
                CHECK(value != NULL, "%s %.4s returned NULL", name, (char *)&selectors[i]);
                if (selectors[i] == 'tdcf' && value) CFRelease(value);  // copy semantics
            }
            // Too-small buffers must be rejected, not overrun (ASan would catch overruns).
            if (size >= 4) {
                void *small = calloc(1, 1);
                UInt32 smallGot = 0;
                OSStatus small_status = (*gDriver)->GetPropertyData(gDriver, object, 0, &a, 0, NULL, 1, &smallGot, small);
                CHECK(small_status != 0 || smallGot <= 1, "%s %.4s small buffer accepted (%u)", name,
                      (char *)&selectors[i], smallGot);
                free(small);
            }
            free(buffer);
            seen++;
        }
    }
    printf("  %-8s %d property reads\n", name, seen);
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : "build/ToneDown.driver/Contents/MacOS/ToneDownDriver";
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        fprintf(stderr, "dlopen %s: %s\n", path, dlerror());
        return 1;
    }
    void *(*create)(CFAllocatorRef, CFUUIDRef) = (void *(*)(CFAllocatorRef, CFUUIDRef))dlsym(handle, "ToneDown_Create");
    CHECK(create != NULL, "factory symbol missing");
    if (!create) return 1;
    CHECK(create(NULL, IUnknownUUID) == NULL, "factory answered the wrong type");
    gDriver = (AudioServerPlugInDriverRef)create(NULL, kAudioServerPlugInTypeUUID);
    CHECK(gDriver != NULL, "factory returned NULL");
    if (!gDriver) return 1;

    void *iface = NULL;
    HRESULT hr = (*gDriver)->QueryInterface(gDriver, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &iface);
    CHECK(hr == 0 && iface == gDriver, "QueryInterface driver interface");
    hr = (*gDriver)->QueryInterface(gDriver, CFUUIDGetUUIDBytes(kAudioServerPlugInTypeUUID), &iface);
    CHECK(hr != 0, "QueryInterface accepted a bogus interface");

    AudioServerPlugInHostInterface *hostPtr = &gHostInterface;
    CHECK((*gDriver)->Initialize(gDriver, hostPtr) == 0, "Initialize");

    // 1. Starts withdrawn: no device until the app says so.
    CHECK(DeviceCount() == 0, "device published before activation");
    Walk(kAudioObjectPlugInObject, "plug-in");

    // 2. Activate with a 2 s latency at 48 kHz.
    SetConfig(1, 96000, 0);
    CHECK(DeviceCount() == 1, "device not published after activation");
    CHECK(gDeviceListChanges >= 1, "no device-list notification");
    CHECK(GetU32(2, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) == 96000, "latency not applied");
    CHECK(GetU32(2, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput) == 0, "input latency should be 0");
    CHECK(GetU32(2, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal) == 1, "not alive");
    CHECK(GetU32(2, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) == 1,
          "can't be default");
    CHECK(GetU32(2, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput) == 0,
          "should not take alert sounds");
    {
        AudioObjectPropertyAddress a = Addr(kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal);
        CFStringRef uid = CFSTR("dev.tonedown.sync");
        AudioObjectID found = 0;
        UInt32 got = 0;
        OSStatus s = (*gDriver)->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &a, sizeof uid, &uid,
                                                 sizeof found, &got, &found);
        CHECK(s == 0 && found == 2, "TranslateUIDToDevice %d -> %u", (int)s, found);
        CFStringRef other = CFSTR("nope");
        s = (*gDriver)->GetPropertyData(gDriver, kAudioObjectPlugInObject, 0, &a, sizeof other, &other, sizeof found,
                                        &got, &found);
        CHECK(s == 0 && found == kAudioObjectUnknown, "TranslateUIDToDevice matched a wrong UID");
    }
    Walk(kAudioObjectPlugInObject, "plug-in");
    Walk(2, "device");
    Walk(3, "stream");
    Walk(4, "volume");
    Walk(5, "mute");

    // 3. Latency change while published goes through the host.
    int before = gConfigChanges;
    SetConfig(-1, 144000, 0);
    CHECK(gConfigChanges == before + 1, "latency change did not request a config change");
    CHECK(GetU32(2, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) == 144000, "latency not updated");
    before = gConfigChanges;
    SetConfig(1, 144000, 0);  // plain heartbeat
    CHECK(gConfigChanges == before, "heartbeat requested a config change");

    // 3b. A host that defers: one request in flight, Perform applies the latest value.
    const AudioObjectPropertySelector kLatency = kAudioDevicePropertyLatency;
    const AudioObjectPropertyScope kOut = kAudioObjectPropertyScopeOutput;
    gHostMode = HOST_DEFER;
    before = gConfigChanges;
    SetConfig(1, 150000, 0);
    SetConfig(1, 150000, 0);
    SetConfig(1, 151000, 0);
    CHECK(gConfigChanges == before + 1, "heartbeats re-requested a pending change (%d)", gConfigChanges - before);
    CHECK(GetU32(2, kLatency, kOut) == 144000, "latency changed before Perform");
    FinishDeferred(true);
    CHECK(GetU32(2, kLatency, kOut) == 151000, "Perform didn't apply the latest pending value");
    //     Abort keeps the old value, and the next heartbeat asks again.
    before = gConfigChanges;
    SetConfig(1, 152000, 0);
    FinishDeferred(false);
    CHECK(GetU32(2, kLatency, kOut) == 151000, "abort changed the latency");
    SetConfig(1, 152000, 0);
    CHECK(gConfigChanges == before + 2, "no new request after an abort");
    FinishDeferred(true);
    CHECK(GetU32(2, kLatency, kOut) == 152000, "latency after abort + retry");
    //     A host that refuses: the value stays, and the next heartbeat retries.
    gHostMode = HOST_REFUSE;
    before = gConfigChanges;
    SetConfig(1, 153000, 0);
    CHECK(GetU32(2, kLatency, kOut) == 152000, "refused change was applied anyway");
    gHostMode = HOST_SYNC;
    SetConfig(1, 153000, 0);
    CHECK(GetU32(2, kLatency, kOut) == 153000 && gConfigChanges == before + 2, "not retried after a refusal");
    //     A refused rate change on a published device reports the error and keeps the rate.
    gHostMode = HOST_REFUSE;
    {
        AudioObjectPropertyAddress a = Addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
        Float64 rate = 44100;
        CHECK((*gDriver)->SetPropertyData(gDriver, 2, 0, &a, 0, NULL, sizeof rate, &rate) != 0, "refusal not reported");
        CHECK(GetF64(2, kAudioDevicePropertyNominalSampleRate) == 48000, "refused rate change was applied");
    }
    gHostMode = HOST_SYNC;

    // 4. Volume and mute.
    {
        AudioObjectPropertyAddress a = Addr(kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal);
        Float32 half = 0.5f;
        CHECK((*gDriver)->SetPropertyData(gDriver, 4, 0, &a, 0, NULL, sizeof half, &half) == 0, "set volume");
        CHECK(GetF32(4, kAudioLevelControlPropertyScalarValue) == 0.5f, "volume scalar");
        Float32 db = GetF32(4, kAudioLevelControlPropertyDecibelValue);
        CHECK(db < -11.9f && db > -12.1f, "volume dB %f", db);
        a.mSelector = kAudioLevelControlPropertyDecibelValue;
        Float32 zero = 0.0f;
        CHECK((*gDriver)->SetPropertyData(gDriver, 4, 0, &a, 0, NULL, sizeof zero, &zero) == 0, "set dB");
        CHECK(GetF32(4, kAudioLevelControlPropertyScalarValue) == 1.0f, "0 dB -> scalar 1");
        a.mSelector = kAudioLevelControlPropertyConvertScalarToDecibels;
        Float32 v = 0.0f;
        UInt32 got = 0;
        (*gDriver)->GetPropertyData(gDriver, 4, 0, &a, 0, NULL, sizeof v, &got, &v);
        CHECK(v == -64.0f, "scalar 0 -> min dB (%f)", v);
        AudioObjectPropertyAddress m = Addr(kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal);
        UInt32 on = 1;
        CHECK((*gDriver)->SetPropertyData(gDriver, 5, 0, &m, 0, NULL, sizeof on, &on) == 0, "set mute");
        CHECK(GetU32(5, kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal) == 1, "mute");
    }

    // 5. Sample rate.
    {
        AudioObjectPropertyAddress a = Addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
        Float64 rate = 44100;
        CHECK((*gDriver)->SetPropertyData(gDriver, 2, 0, &a, 0, NULL, sizeof rate, &rate) == 0, "set rate");
        CHECK(GetF64(2, kAudioDevicePropertyNominalSampleRate) == 44100, "rate not applied");
        AudioObjectPropertyAddress f = Addr(kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal);
        AudioStreamBasicDescription asbd;
        UInt32 got = 0;
        (*gDriver)->GetPropertyData(gDriver, 3, 0, &f, 0, NULL, sizeof asbd, &got, &asbd);
        CHECK(asbd.mSampleRate == 44100 && asbd.mChannelsPerFrame == 2 && asbd.mBitsPerChannel == 32,
              "stream format didn't follow");
        Float64 bogus = 12345;
        CHECK((*gDriver)->SetPropertyData(gDriver, 2, 0, &a, 0, NULL, sizeof bogus, &bogus) != 0, "bogus rate accepted");
        rate = 48000;
        (*gDriver)->SetPropertyData(gDriver, 2, 0, &a, 0, NULL, sizeof rate, &rate);
    }

    // 6. IO: the clock advances with the host clock.
    {
        CHECK((*gDriver)->StartIO(gDriver, 2, 1) == 0, "StartIO");
        CHECK(GetU32(2, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 1, "not running");
        Boolean willDo = 0, inPlace = 0;
        (*gDriver)->WillDoIOOperation(gDriver, 2, 1, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace);
        CHECK(willDo, "should take WriteMix");
        (*gDriver)->WillDoIOOperation(gDriver, 2, 1, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace);
        CHECK(!willDo, "should not read input");
        Float64 sample = -1;
        UInt64 host = 0, seed = 0;
        (*gDriver)->GetZeroTimeStamp(gDriver, 2, 1, &sample, &host, &seed);
        CHECK(sample == 0 && seed >= 1, "first zero timestamp");
        const UInt64 firstSeed = seed;
        usleep(800 * 1000);  // > 2 periods of 16384 frames at 48 kHz
        (*gDriver)->GetZeroTimeStamp(gDriver, 2, 1, &sample, &host, &seed);
        (*gDriver)->GetZeroTimeStamp(gDriver, 2, 1, &sample, &host, &seed);
        CHECK(sample >= 16384 && sample <= 3 * 16384, "zero timestamp didn't advance (%f)", sample);
        float mix[512 * 2] = {0};
        AudioServerPlugInIOCycleInfo cycle;
        memset(&cycle, 0, sizeof cycle);
        CHECK((*gDriver)->BeginIOOperation(gDriver, 2, 1, kAudioServerPlugInIOOperationWriteMix, 512, &cycle) == 0, "begin");
        CHECK((*gDriver)->DoIOOperation(gDriver, 2, 3, 1, kAudioServerPlugInIOOperationWriteMix, 512, &cycle, mix, NULL) == 0,
              "write mix");
        CHECK((*gDriver)->EndIOOperation(gDriver, 2, 1, kAudioServerPlugInIOOperationWriteMix, 512, &cycle) == 0, "end");

        // Click probe: a loud onset at frame 100 is timestamped from the cycle's output time.
        CFMutableDictionaryRef probe = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                                 &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(probe, CFSTR("probe"), kCFBooleanTrue);
        AudioObjectPropertyAddress pa = Addr('tdcf', kAudioObjectPropertyScopeGlobal);
        CFPropertyListRef plist = probe;
        (*gDriver)->SetPropertyData(gDriver, 1, 0, &pa, 0, NULL, sizeof plist, &plist);
        CFRelease(probe);
        cycle.mOutputTime.mHostTime = 1000000000ULL;
        cycle.mDeviceHostTicksPerFrame = 500.0;
        mix[100 * 2] = 0.8f;
        (*gDriver)->DoIOOperation(gDriver, 2, 3, 1, kAudioServerPlugInIOOperationWriteMix, 512, &cycle, mix, NULL);
        cycle.mOutputTime.mHostTime += 512 * 500;  // the click continues into the next buffer
        mix[100 * 2] = 0.0f;
        mix[0] = 0.8f;
        (*gDriver)->DoIOOperation(gDriver, 2, 3, 1, kAudioServerPlugInIOOperationWriteMix, 512, &cycle, mix, NULL);
        CFPropertyListRef config = NULL;
        UInt32 got = 0;
        (*gDriver)->GetPropertyData(gDriver, 1, 0, &pa, 0, NULL, sizeof config, &got, &config);
        CFArrayRef clicks = config ? CFDictionaryGetValue((CFDictionaryRef)config, CFSTR("clicks")) : NULL;
        SInt64 first = 0;
        if (clicks && CFArrayGetCount(clicks) > 0) {
            CFNumberGetValue(CFArrayGetValueAtIndex(clicks, 0), kCFNumberSInt64Type, &first);
        }
        CHECK(clicks && CFArrayGetCount(clicks) == 1, "probe should see exactly one click");
        CHECK(first == 1000000000LL + 100 * 500, "probe click time %lld", (long long)first);
        if (config) CFRelease(config);
        // A rate change during IO restarts the timeline under a new seed.
        AudioObjectPropertyAddress ra = Addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
        Float64 newRate = 44100;
        (*gDriver)->SetPropertyData(gDriver, 2, 0, &ra, 0, NULL, sizeof newRate, &newRate);
        (*gDriver)->GetZeroTimeStamp(gDriver, 2, 1, &sample, &host, &seed);
        CHECK(sample == 0 && seed == firstSeed + 1, "timeline after a rate change (sample %f seed %llu)", sample,
              (unsigned long long)seed);
        newRate = 48000;
        (*gDriver)->SetPropertyData(gDriver, 2, 0, &ra, 0, NULL, sizeof newRate, &newRate);

        CHECK((*gDriver)->StopIO(gDriver, 2, 1) == 0, "StopIO");
        CHECK((*gDriver)->StopIO(gDriver, 2, 1) != 0, "unbalanced StopIO accepted");
    }

    // 7. Heartbeat: the device disappears on its own when the app goes quiet.
    {
        SetConfig(1, -1, 1.0);  // 1 s timeout for the test
        int changes = gDeviceListChanges;
        usleep(400 * 1000);
        SetConfig(1, -1, 1.0);  // still alive
        usleep(700 * 1000);
        CHECK(DeviceCount() == 1, "expired while heartbeats were arriving");
        usleep(1600 * 1000);
        CHECK(DeviceCount() == 0, "device survived a missing heartbeat");
        CHECK(gDeviceListChanges > changes, "no notification on expiry");
        CHECK(GetU32(2, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal) == 0, "still alive");
        // An unpublished device takes a new latency without a config change.
        before = gConfigChanges;
        SetConfig(0, 48000, 5.0);
        CHECK(gConfigChanges == before, "config change requested while withdrawn");
        CHECK(GetU32(2, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) == 48000, "latency while withdrawn");
        SetConfig(1, -1, -1);
        CHECK(DeviceCount() == 1, "re-activation");
        SetConfig(0, -1, -1);
        CHECK(DeviceCount() == 0, "explicit deactivation");
    }

    // 8. Garbage in.
    {
        AudioObjectPropertyAddress a = Addr('tdcf', kAudioObjectPropertyScopeGlobal);
        CFPropertyListRef notDict = CFSTR("hello");
        CHECK((*gDriver)->SetPropertyData(gDriver, 1, 0, &a, 0, NULL, sizeof notDict, &notDict) != 0, "non-dict config");
        AudioObjectPropertyAddress unknown = Addr('zzzz', kAudioObjectPropertyScopeGlobal);
        CHECK(!(*gDriver)->HasProperty(gDriver, 2, 0, &unknown), "unknown property claimed");
        UInt32 size = 0;
        CHECK((*gDriver)->GetPropertyDataSize(gDriver, 99, 0, &unknown, 0, NULL, &size) != 0, "bad object accepted");
    }

    if (gFailures) {
        fprintf(stderr, "%d failure(s)\n", gFailures);
        return 1;
    }
    printf("Driver harness: all checks passed (%d config changes, %d device-list notifications)\n", gConfigChanges,
           gDeviceListChanges);
    return 0;
}
