// ToneDown sync driver.
//
// A virtual output device whose only job is to tell apps the truth about
// ToneDown's playback delay. Every video player on macOS asks the output device
// for its latency and holds the picture back by that much; that is how video
// stays in sync with AirPlay speakers (~2 s) and Bluetooth headphones. When
// ToneDown makes this device the default output and reports its delay as the
// device latency, players delay the picture to match, so sound and picture stay
// in sync no matter how far ahead ToneDown listens.
//
// The device is a null sink. ToneDown captures what apps play with a Core Audio
// process tap, delays and censors it, and plays it on the real output device.
//
// The device only exists while the ToneDown app keeps it alive with a
// heartbeat (the custom 'tdcf' property on the plug-in object). If the app
// quits or crashes, the device disappears within a few seconds and macOS falls
// back to the real speakers on its own.
//
// Runs inside the Core Audio driver service: no client HAL calls, no file
// access, and the IO entry points never block for long or allocate.

#include <CoreAudio/AudioServerPlugIn.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>

#define TD_EXPORT __attribute__((visibility("default")))

// MARK: Constants

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Device = 2,
    kObjectID_Stream = 3,
    kObjectID_Volume = 4,
    kObjectID_Mute = 5,
};

enum {
    kChange_Latency = 1,
    kChange_SampleRate = 2,
};

#define kDriverVersion 1
#define kDeviceUID "dev.tonedown.sync"
#define kDeviceModelUID "dev.tonedown.sync.model"
#define kDeviceName "ToneDown"
#define kManufacturerName "ToneDown"
#define kConfigApp "dev.tonedown.ToneDown"
#define kChannels 2
#define kBytesPerFrame (kChannels * (UInt32)sizeof(Float32))
#define kZeroTimeStampPeriod 16384
#define kVolumeMinDB (-64.0f)
#define kVolumeMaxDB (0.0f)
#define kMaxLatencyFrames (48000u * 30u)
#define kDefaultHeartbeatTimeout 5.0
#define kChangeTimeout 5.0

/// Custom property on the plug-in object. Set: a CFDictionary with optional
/// keys "active" (bool), "latency" (frames), "timeout" (seconds), "probe"
/// (bool). Every set counts as a heartbeat. Get: the same keys plus
/// "version", "running" and, while probing, "clicks": the host times at which
/// recent loud onsets (test clicks) were presented to the device.
#define kCustomPropertyConfig 'tdcf'
#define kProbeSlots 8
#define kProbeThreshold 0.25f

static const Float64 kSampleRates[] = {44100.0, 48000.0, 88200.0, 96000.0};
#define kSampleRateCount (sizeof(kSampleRates) / sizeof(kSampleRates[0]))

// MARK: State

static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;  // everything below except IO timing
static pthread_mutex_t gIOMutex = PTHREAD_MUTEX_INITIALIZER;     // IO timing

static AudioServerPlugInHostRef gHost = NULL;
static UInt32 gRefCount = 0;

static bool gActive = false;
static UInt64 gLastHeartbeat = 0;            // mach_absolute_time (stops during sleep)
static Float64 gHeartbeatTimeout = kDefaultHeartbeatTimeout;
static UInt32 gLatencyFrames = 0;
static UInt32 gPendingLatencyFrames = 0;
// One latency change in flight at a time; a request the host never answers
// goes stale after kChangeTimeout seconds and may be sent again.
static bool gLatencyChangePending = false;
static UInt64 gLatencyRequestTime = 0;
static Float64 gPendingSampleRate = 48000.0;
static Float32 gVolumeScalar = 1.0f;
static bool gMuted = false;
static bool gStreamActive = true;
static dispatch_source_t gWatchdog = NULL;

// Written once in Initialize, read anywhere.
static Float64 gHostTicksPerSecond = 0.0;

// IO timing (gIOMutex). DoIOOperation reads gHostTicksPerFrame unlocked, for
// probe timestamps only.
static Float64 gSampleRate = 48000.0;
static Float64 gHostTicksPerFrame = 0.0;
static UInt32 gIOCount = 0;
static UInt64 gAnchorHostTime = 0;
static UInt64 gNumberTimeStamps = 0;
static UInt64 gTimelineSeed = 1;  // bumped when the timeline restarts (rate change)

// Click probe (diagnostics). Written only by the IO thread.
static _Atomic bool gProbe = false;
static _Atomic UInt64 gProbeClicks[kProbeSlots];
static _Atomic UInt32 gProbeCount = 0;
static UInt64 gProbeLastLoud = 0;

// MARK: Helpers

static inline AudioObjectPropertyAddress Address(AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return address;
}

static bool IsSupportedRate(Float64 rate) {
    for (size_t i = 0; i < kSampleRateCount; i++) {
        if (rate == kSampleRates[i]) return true;
    }
    return false;
}

static Float32 ScalarToDB(Float32 scalar) {
    if (!(scalar > 0.0f)) return kVolumeMinDB;
    if (scalar > 1.0f) scalar = 1.0f;
    Float32 db = 40.0f * log10f(scalar);  // amplitude = scalar^2
    return db < kVolumeMinDB ? kVolumeMinDB : db;
}

static Float32 DBToScalar(Float32 db) {
    if (!(db > kVolumeMinDB)) return 0.0f;
    if (db > kVolumeMaxDB) db = kVolumeMaxDB;
    return powf(10.0f, db / 40.0f);
}

static void FillFormat(AudioStreamBasicDescription *format, Float64 rate) {
    memset(format, 0, sizeof *format);
    format->mSampleRate = rate;
    format->mFormatID = kAudioFormatLinearPCM;
    format->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format->mBytesPerPacket = kBytesPerFrame;
    format->mFramesPerPacket = 1;
    format->mBytesPerFrame = kBytesPerFrame;
    format->mChannelsPerFrame = kChannels;
    format->mBitsPerChannel = 32;
}

static Float64 CurrentSampleRate(void) {
    pthread_mutex_lock(&gIOMutex);
    Float64 rate = gSampleRate;
    pthread_mutex_unlock(&gIOMutex);
    return rate;
}

/// Applies a new rate and restarts the timeline, which tells the host (via a
/// new seed) that earlier zero timestamps no longer line up.
static void SetSampleRate(Float64 rate) {
    pthread_mutex_lock(&gIOMutex);
    gSampleRate = rate;
    gHostTicksPerFrame = gHostTicksPerSecond / rate;
    gAnchorHostTime = mach_absolute_time();
    gNumberTimeStamps = 0;
    gTimelineSeed++;
    pthread_mutex_unlock(&gIOMutex);
}

static void Notify(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress *addresses) {
    AudioServerPlugInHostRef host = gHost;
    if (host) host->PropertiesChanged(host, object, count, addresses);
}

/// Publishes or withdraws the device. Called without gStateMutex held. The
/// host only knows the device object while it is published, so device-level
/// notifications go out only when withdrawing (before the list changes).
static void NotifyActiveChanged(bool active) {
    if (!active) {
        AudioObjectPropertyAddress device[] = {Address(kAudioDevicePropertyDeviceIsAlive),
                                               Address(kAudioDevicePropertyDeviceCanBeDefaultDevice)};
        Notify(kObjectID_Device, 2, device);
    }
    AudioObjectPropertyAddress plugin[] = {Address(kAudioPlugInPropertyDeviceList),
                                           Address(kAudioObjectPropertyOwnedObjects)};
    Notify(kObjectID_PlugIn, 2, plugin);
}

static void WatchdogTick(void *context) {
    (void)context;
    bool expired = false;
    pthread_mutex_lock(&gStateMutex);
    if (gActive && gHostTicksPerSecond > 0) {
        Float64 elapsed = (Float64)(mach_absolute_time() - gLastHeartbeat) / gHostTicksPerSecond;
        if (elapsed > gHeartbeatTimeout) {
            gActive = false;
            expired = true;
        }
    }
    pthread_mutex_unlock(&gStateMutex);
    if (expired) NotifyActiveChanged(false);
}

// MARK: Config property

static bool NumberValue(CFDictionaryRef dict, const char *key, Float64 *out) {
    CFStringRef name = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    if (!name) return false;
    CFTypeRef value = CFDictionaryGetValue(dict, name);
    CFRelease(name);
    if (!value) return false;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)value) ? 1.0 : 0.0;
        return true;
    }
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        return CFNumberGetValue((CFNumberRef)value, kCFNumberFloat64Type, out);
    }
    return false;
}

static OSStatus ApplyConfig(CFPropertyListRef plist) {
    if (!plist || CFGetTypeID(plist) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
    CFDictionaryRef dict = (CFDictionaryRef)plist;
    Float64 active = -1, latency = -1, timeout = -1, probe = -1;
    bool hasActive = NumberValue(dict, "active", &active);
    bool hasLatency = NumberValue(dict, "latency", &latency);
    bool hasTimeout = NumberValue(dict, "timeout", &timeout);
    if (NumberValue(dict, "probe", &probe)) {
        if (probe != 0 && !atomic_load(&gProbe)) atomic_store(&gProbeCount, 0);
        atomic_store(&gProbe, probe != 0);
    }

    bool requestLatency = false;
    pthread_mutex_lock(&gStateMutex);
    const UInt64 now = mach_absolute_time();
    gLastHeartbeat = now;
    if (hasTimeout && timeout >= 0.5 && timeout <= 600) gHeartbeatTimeout = timeout;
    const bool wasActive = gActive;
    if (hasActive) gActive = active != 0;
    const bool nowActive = gActive;
    if (hasLatency && latency >= 0) {
        UInt32 frames = latency > kMaxLatencyFrames ? kMaxLatencyFrames : (UInt32)llround(latency);
        gPendingLatencyFrames = frames;
        if (frames != gLatencyFrames) {
            // Latency is part of the IO configuration: while the device stays
            // published the host has to quiesce IO first, and Perform applies
            // the latest pending value. A device being published or withdrawn
            // by this message has no IO to disturb, so it changes right away.
            if (wasActive && nowActive) {
                const bool stale = gHostTicksPerSecond > 0 &&
                                   (Float64)(now - gLatencyRequestTime) / gHostTicksPerSecond > kChangeTimeout;
                if (!gLatencyChangePending || stale) {
                    gLatencyChangePending = true;
                    gLatencyRequestTime = now;
                    requestLatency = true;
                }
            } else {
                gLatencyFrames = frames;
            }
        }
    }
    pthread_mutex_unlock(&gStateMutex);

    if (requestLatency) {
        OSStatus status = gHost ? gHost->RequestDeviceConfigurationChange(gHost, kObjectID_Device, kChange_Latency, NULL)
                                : kAudioHardwareUnspecifiedError;
        if (status != kAudioHardwareNoError) {
            // Keep the current value; the next heartbeat asks again.
            pthread_mutex_lock(&gStateMutex);
            gLatencyChangePending = false;
            pthread_mutex_unlock(&gStateMutex);
        }
    }
    if (nowActive != wasActive) NotifyActiveChanged(nowActive);
    return kAudioHardwareNoError;
}

static CFDictionaryRef CopyConfig(void) {
    pthread_mutex_lock(&gStateMutex);
    int active = gActive ? 1 : 0;
    int latency = (int)gLatencyFrames;
    double timeout = gHeartbeatTimeout;
    pthread_mutex_unlock(&gStateMutex);
    pthread_mutex_lock(&gIOMutex);
    int running = (int)gIOCount;
    double rate = gSampleRate;
    pthread_mutex_unlock(&gIOMutex);
    int version = kDriverVersion;

    CFStringRef keys[] = {CFSTR("version"), CFSTR("active"), CFSTR("latency"), CFSTR("running"),
                          CFSTR("sampleRate"), CFSTR("timeout")};
    CFNumberRef values[] = {
        CFNumberCreate(NULL, kCFNumberIntType, &version), CFNumberCreate(NULL, kCFNumberIntType, &active),
        CFNumberCreate(NULL, kCFNumberIntType, &latency), CFNumberCreate(NULL, kCFNumberIntType, &running),
        CFNumberCreate(NULL, kCFNumberDoubleType, &rate), CFNumberCreate(NULL, kCFNumberDoubleType, &timeout),
    };
    const size_t count = sizeof(keys) / sizeof(keys[0]);
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                            &kCFTypeDictionaryValueCallBacks);
    for (size_t i = 0; i < count; i++) {
        if (values[i]) {
            CFDictionarySetValue(dict, keys[i], values[i]);
            CFRelease(values[i]);
        }
    }
    if (dict && atomic_load(&gProbe)) {
        CFMutableArrayRef clicks = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        UInt32 total = atomic_load(&gProbeCount);
        UInt32 first = total > kProbeSlots ? total - kProbeSlots : 0;
        for (UInt32 i = first; clicks && i < total; i++) {
            SInt64 host = (SInt64)atomic_load(&gProbeClicks[i % kProbeSlots]);
            CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &host);
            if (number) {
                CFArrayAppendValue(clicks, number);
                CFRelease(number);
            }
        }
        if (clicks) {
            CFDictionarySetValue(dict, CFSTR("clicks"), clicks);
            CFRelease(clicks);
        }
    }
    return dict;
}

// MARK: IUnknown

static HRESULT TD_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG TD_AddRef(void *inDriver);
static ULONG TD_Release(void *inDriver);
static OSStatus TD_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus TD_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus TD_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus TD_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus TD_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                      const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus TD_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                    UInt64 inChangeAction, void *inChangeInfo);
static OSStatus TD_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                  UInt64 inChangeAction, void *inChangeInfo);
static Boolean TD_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                              const AudioObjectPropertyAddress *inAddress);
static OSStatus TD_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                      pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                      Boolean *outIsSettable);
static OSStatus TD_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                       pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                       UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus TD_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                   pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
                                   UInt32 *outDataSize, void *outData);
static OSStatus TD_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                   pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
                                   const void *inData);
static OSStatus TD_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus TD_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus TD_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                    UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus TD_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                     UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo,
                                     Boolean *outWillDoInPlace);
static OSStatus TD_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                    UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                    const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus TD_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                 AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                                 UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo,
                                 void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus TD_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                  UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                  const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    ._reserved = NULL,
    .QueryInterface = TD_QueryInterface,
    .AddRef = TD_AddRef,
    .Release = TD_Release,
    .Initialize = TD_Initialize,
    .CreateDevice = TD_CreateDevice,
    .DestroyDevice = TD_DestroyDevice,
    .AddDeviceClient = TD_AddDeviceClient,
    .RemoveDeviceClient = TD_RemoveDeviceClient,
    .PerformDeviceConfigurationChange = TD_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange = TD_AbortDeviceConfigurationChange,
    .HasProperty = TD_HasProperty,
    .IsPropertySettable = TD_IsPropertySettable,
    .GetPropertyDataSize = TD_GetPropertyDataSize,
    .GetPropertyData = TD_GetPropertyData,
    .SetPropertyData = TD_SetPropertyData,
    .StartIO = TD_StartIO,
    .StopIO = TD_StopIO,
    .GetZeroTimeStamp = TD_GetZeroTimeStamp,
    .WillDoIOOperation = TD_WillDoIOOperation,
    .BeginIOOperation = TD_BeginIOOperation,
    .DoIOOperation = TD_DoIOOperation,
    .EndIOOperation = TD_EndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

/// CFPlugIn factory named in Info.plist.
TD_EXPORT void *ToneDown_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    if (requestedTypeUUID && CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) return gDriverRef;
    return NULL;
}

static HRESULT TD_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (inDriver != gDriverRef || !outInterface) return kAudioHardwareBadObjectError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (!requested) return kAudioHardwareIllegalOperationError;
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gStateMutex);
        ++gRefCount;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG TD_AddRef(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    ULONG count = ++gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static ULONG TD_Release(void *inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    if (gRefCount > 0) --gRefCount;
    ULONG count = gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

// MARK: Basic operations

static OSStatus TD_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = inHost;

    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    pthread_mutex_lock(&gIOMutex);
    gHostTicksPerSecond = 1e9 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerFrame = gHostTicksPerSecond / gSampleRate;
    pthread_mutex_unlock(&gIOMutex);

    if (!gWatchdog) {
        dispatch_queue_t queue = dispatch_queue_create("dev.tonedown.driver.watchdog", DISPATCH_QUEUE_SERIAL);
        gWatchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        if (gWatchdog) {
            dispatch_source_set_timer(gWatchdog, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
                                      NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
            dispatch_source_set_event_handler_f(gWatchdog, WatchdogTick);
            dispatch_resume(gWatchdog);
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus TD_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus TD_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus TD_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inClientInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus TD_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                      const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inClientInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus TD_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                    UInt64 inChangeAction, void *inChangeInfo) {
    (void)inChangeInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    switch (inChangeAction) {
    case kChange_Latency:
        pthread_mutex_lock(&gStateMutex);
        gLatencyFrames = gPendingLatencyFrames;
        gLatencyChangePending = false;
        pthread_mutex_unlock(&gStateMutex);
        break;
    case kChange_SampleRate: {
        pthread_mutex_lock(&gStateMutex);
        Float64 rate = gPendingSampleRate;
        pthread_mutex_unlock(&gStateMutex);
        if (!IsSupportedRate(rate)) return kAudioHardwareIllegalOperationError;
        SetSampleRate(rate);
        break;
    }
    default:
        return kAudioHardwareBadDeviceError;
    }
    return kAudioHardwareNoError;
}

static OSStatus TD_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                  UInt64 inChangeAction, void *inChangeInfo) {
    (void)inChangeInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (inChangeAction == kChange_Latency) {
        // The value stays as it was; the next heartbeat asks again.
        pthread_mutex_lock(&gStateMutex);
        gLatencyChangePending = false;
        pthread_mutex_unlock(&gStateMutex);
    }
    return kAudioHardwareNoError;
}

// MARK: Property plumbing

/// Copies `count` items of `itemSize` bytes, truncated to what fits in `inDataSize`.
static OSStatus CopyArray(const void *items, UInt32 itemSize, UInt32 count, UInt32 inDataSize, UInt32 *outDataSize,
                          void *outData) {
    UInt32 fit = itemSize ? inDataSize / itemSize : 0;
    if (fit > count) fit = count;
    if (fit) memcpy(outData, items, (size_t)fit * itemSize);
    *outDataSize = fit * itemSize;
    return kAudioHardwareNoError;
}

#define REQUIRE_SIZE(type)                                                                                             \
    do {                                                                                                               \
        if (inDataSize < sizeof(type)) return kAudioHardwareBadPropertySizeError;                                      \
    } while (0)

static bool IsActive(void) {
    pthread_mutex_lock(&gStateMutex);
    bool active = gActive;
    pthread_mutex_unlock(&gStateMutex);
    return active;
}

// --- Plug-in

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyBoxList:
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyDeviceList:
    case kAudioPlugInPropertyTranslateUIDToDevice:
    case kAudioPlugInPropertyResourceBundle:
    case kAudioObjectPropertyCustomPropertyInfoList:
    case kCustomPropertyConfig:
        return true;
    }
    return false;
}

static OSStatus PlugIn_GetPropertyDataSize(const AudioObjectPropertyAddress *address, UInt32 *outDataSize) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass: *outDataSize = sizeof(AudioClassID); return 0;
    case kAudioObjectPropertyOwner: *outDataSize = sizeof(AudioObjectID); return 0;
    case kAudioObjectPropertyManufacturer: *outDataSize = sizeof(CFStringRef); return 0;
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: *outDataSize = IsActive() ? sizeof(AudioObjectID) : 0; return 0;
    case kAudioPlugInPropertyBoxList: *outDataSize = 0; return 0;
    case kAudioPlugInPropertyTranslateUIDToBox:
    case kAudioPlugInPropertyTranslateUIDToDevice: *outDataSize = sizeof(AudioObjectID); return 0;
    case kAudioPlugInPropertyResourceBundle: *outDataSize = sizeof(CFStringRef); return 0;
    case kAudioObjectPropertyCustomPropertyInfoList: *outDataSize = sizeof(AudioServerPlugInCustomPropertyInfo); return 0;
    case kCustomPropertyConfig: *outDataSize = sizeof(CFPropertyListRef); return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus PlugIn_GetPropertyData(const AudioObjectPropertyAddress *address, UInt32 inQualifierDataSize,
                                       const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize,
                                       void *outData) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = kAudioObjectClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = kAudioPlugInClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyOwner:
        REQUIRE_SIZE(AudioObjectID);
        *(AudioObjectID *)outData = kAudioObjectUnknown;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
    case kAudioObjectPropertyManufacturer:
        REQUIRE_SIZE(CFStringRef);
        *(CFStringRef *)outData = CFSTR(kManufacturerName);
        *outDataSize = sizeof(CFStringRef);
        return 0;
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        AudioObjectID device = kObjectID_Device;
        return CopyArray(&device, sizeof device, IsActive() ? 1 : 0, inDataSize, outDataSize, outData);
    }
    case kAudioPlugInPropertyBoxList:
        *outDataSize = 0;
        return 0;
    case kAudioPlugInPropertyTranslateUIDToBox:
        REQUIRE_SIZE(AudioObjectID);
        *(AudioObjectID *)outData = kAudioObjectUnknown;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        REQUIRE_SIZE(AudioObjectID);
        if (inQualifierDataSize != sizeof(CFStringRef) || !inQualifierData) return kAudioHardwareBadPropertySizeError;
        CFStringRef uid = *(const CFStringRef *)inQualifierData;
        bool match = uid && CFGetTypeID(uid) == CFStringGetTypeID() && CFStringCompare(uid, CFSTR(kDeviceUID), 0) == kCFCompareEqualTo;
        *(AudioObjectID *)outData = (match && IsActive()) ? kObjectID_Device : kAudioObjectUnknown;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
    }
    case kAudioPlugInPropertyResourceBundle:
        REQUIRE_SIZE(CFStringRef);
        *(CFStringRef *)outData = CFSTR("");
        *outDataSize = sizeof(CFStringRef);
        return 0;
    case kAudioObjectPropertyCustomPropertyInfoList: {
        AudioServerPlugInCustomPropertyInfo info = {kCustomPropertyConfig, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                                                    kAudioServerPlugInCustomPropertyDataTypeNone};
        return CopyArray(&info, sizeof info, 1, inDataSize, outDataSize, outData);
    }
    case kCustomPropertyConfig:
        REQUIRE_SIZE(CFPropertyListRef);
        *(CFPropertyListRef *)outData = CopyConfig();
        *outDataSize = sizeof(CFPropertyListRef);
        return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

// --- Device

static Boolean Device_HasProperty(const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyRelatedDevices:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioObjectPropertyControlList:
    case kAudioDevicePropertyNominalSampleRate:
    case kAudioDevicePropertyAvailableNominalSampleRates:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyZeroTimeStampPeriod:
    case kAudioDevicePropertyClockIsStable:
    case kAudioDevicePropertyConfigurationApplication:
    case kAudioDevicePropertyStreams:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
        return true;  // input scope answers 0 / empty
    case kAudioDevicePropertyPreferredChannelsForStereo:
    case kAudioDevicePropertyPreferredChannelLayout:
        return address->mScope != kAudioObjectPropertyScopeInput;
    }
    return false;
}

static OSStatus Device_GetPropertyDataSize(const AudioObjectPropertyAddress *address, UInt32 *outDataSize) {
    const bool input = address->mScope == kAudioObjectPropertyScopeInput;
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass: *outDataSize = sizeof(AudioClassID); return 0;
    case kAudioObjectPropertyOwner: *outDataSize = sizeof(AudioObjectID); return 0;
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
    case kAudioDevicePropertyConfigurationApplication: *outDataSize = sizeof(CFStringRef); return 0;
    case kAudioObjectPropertyOwnedObjects: *outDataSize = input ? 0 : 3 * sizeof(AudioObjectID); return 0;
    case kAudioDevicePropertyStreams: *outDataSize = input ? 0 : sizeof(AudioObjectID); return 0;
    case kAudioObjectPropertyControlList: *outDataSize = 2 * sizeof(AudioObjectID); return 0;
    case kAudioDevicePropertyRelatedDevices: *outDataSize = sizeof(AudioObjectID); return 0;
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyZeroTimeStampPeriod:
    case kAudioDevicePropertyClockIsStable: *outDataSize = sizeof(UInt32); return 0;
    case kAudioDevicePropertyNominalSampleRate: *outDataSize = sizeof(Float64); return 0;
    case kAudioDevicePropertyAvailableNominalSampleRates: *outDataSize = kSampleRateCount * sizeof(AudioValueRange); return 0;
    case kAudioDevicePropertyPreferredChannelsForStereo: *outDataSize = 2 * sizeof(UInt32); return 0;
    case kAudioDevicePropertyPreferredChannelLayout:
        *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription));
        return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Device_GetPropertyData(const AudioObjectPropertyAddress *address, UInt32 inDataSize,
                                       UInt32 *outDataSize, void *outData) {
    const bool input = address->mScope == kAudioObjectPropertyScopeInput;
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = kAudioObjectClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = kAudioDeviceClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyOwner:
        REQUIRE_SIZE(AudioObjectID);
        *(AudioObjectID *)outData = kObjectID_PlugIn;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
    case kAudioObjectPropertyName:
        REQUIRE_SIZE(CFStringRef);
        *(CFStringRef *)outData = CFSTR(kDeviceName);
        *outDataSize = sizeof(CFStringRef);
        return 0;
    case kAudioObjectPropertyManufacturer:
        REQUIRE_SIZE(CFStringRef);
        *(CFStringRef *)outData = CFSTR(kManufacturerName);
        *outDataSize = sizeof(CFStringRef);
        return 0;
    case kAudioDevicePropertyDeviceUID:
        REQUIRE_SIZE(CFStringRef);
        *(CFStringRef *)outData = CFSTR(kDeviceUID);
        *outDataSize = sizeof(CFStringRef);
        return 0;
    case kAudioDevicePropertyModelUID:
        REQUIRE_SIZE(CFStringRef);
        *(CFStringRef *)outData = CFSTR(kDeviceModelUID);
        *outDataSize = sizeof(CFStringRef);
        return 0;
    case kAudioDevicePropertyConfigurationApplication:
        REQUIRE_SIZE(CFStringRef);
        *(CFStringRef *)outData = CFSTR(kConfigApp);
        *outDataSize = sizeof(CFStringRef);
        return 0;
    case kAudioObjectPropertyOwnedObjects: {
        AudioObjectID owned[] = {kObjectID_Stream, kObjectID_Volume, kObjectID_Mute};
        return CopyArray(owned, sizeof(AudioObjectID), input ? 0 : 3, inDataSize, outDataSize, outData);
    }
    case kAudioDevicePropertyStreams: {
        AudioObjectID stream = kObjectID_Stream;
        return CopyArray(&stream, sizeof stream, input ? 0 : 1, inDataSize, outDataSize, outData);
    }
    case kAudioObjectPropertyControlList: {
        AudioObjectID controls[] = {kObjectID_Volume, kObjectID_Mute};
        return CopyArray(controls, sizeof(AudioObjectID), 2, inDataSize, outDataSize, outData);
    }
    case kAudioDevicePropertyRelatedDevices: {
        AudioObjectID device = kObjectID_Device;
        return CopyArray(&device, sizeof device, 1, inDataSize, outDataSize, outData);
    }
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyZeroTimeStampPeriod:
    case kAudioDevicePropertyClockIsStable: {
        REQUIRE_SIZE(UInt32);
        UInt32 value = 0;
        switch (address->mSelector) {
        case kAudioDevicePropertyTransportType: value = kAudioDeviceTransportTypeVirtual; break;
        case kAudioDevicePropertyClockDomain: value = 0; break;
        case kAudioDevicePropertyDeviceIsAlive: value = IsActive() ? 1 : 0; break;
        case kAudioDevicePropertyDeviceIsRunning:
            pthread_mutex_lock(&gIOMutex);
            value = gIOCount > 0 ? 1 : 0;
            pthread_mutex_unlock(&gIOMutex);
            break;
        // Only a candidate for the default output while ToneDown is running;
        // never the alert-sound device.
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: value = (!input && IsActive()) ? 1 : 0; break;
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: value = 0; break;
        case kAudioDevicePropertyLatency:
            pthread_mutex_lock(&gStateMutex);
            value = input ? 0 : gLatencyFrames;
            pthread_mutex_unlock(&gStateMutex);
            break;
        case kAudioDevicePropertySafetyOffset: value = 0; break;
        case kAudioDevicePropertyIsHidden: value = 0; break;
        case kAudioDevicePropertyZeroTimeStampPeriod: value = kZeroTimeStampPeriod; break;
        case kAudioDevicePropertyClockIsStable: value = 1; break;
        }
        *(UInt32 *)outData = value;
        *outDataSize = sizeof(UInt32);
        return 0;
    }
    case kAudioDevicePropertyNominalSampleRate:
        REQUIRE_SIZE(Float64);
        *(Float64 *)outData = CurrentSampleRate();
        *outDataSize = sizeof(Float64);
        return 0;
    case kAudioDevicePropertyAvailableNominalSampleRates: {
        AudioValueRange ranges[kSampleRateCount];
        for (size_t i = 0; i < kSampleRateCount; i++) {
            ranges[i].mMinimum = kSampleRates[i];
            ranges[i].mMaximum = kSampleRates[i];
        }
        return CopyArray(ranges, sizeof(AudioValueRange), kSampleRateCount, inDataSize, outDataSize, outData);
    }
    case kAudioDevicePropertyPreferredChannelsForStereo: {
        if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        ((UInt32 *)outData)[0] = 1;
        ((UInt32 *)outData)[1] = 2;
        *outDataSize = 2 * sizeof(UInt32);
        return 0;
    }
    case kAudioDevicePropertyPreferredChannelLayout: {
        UInt32 size = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription));
        if (inDataSize < size) return kAudioHardwareBadPropertySizeError;
        AudioChannelLayout *layout = (AudioChannelLayout *)outData;
        memset(layout, 0, size);
        layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
        layout->mNumberChannelDescriptions = kChannels;
        layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
        layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
        *outDataSize = size;
        return 0;
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

// --- Stream

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
    case kAudioStreamPropertyLatency:
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        return true;
    }
    return false;
}

static OSStatus Stream_GetPropertyDataSize(const AudioObjectPropertyAddress *address, UInt32 *outDataSize) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass: *outDataSize = sizeof(AudioClassID); return 0;
    case kAudioObjectPropertyOwner: *outDataSize = sizeof(AudioObjectID); return 0;
    case kAudioObjectPropertyOwnedObjects: *outDataSize = 0; return 0;
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
    case kAudioStreamPropertyLatency: *outDataSize = sizeof(UInt32); return 0;
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: *outDataSize = sizeof(AudioStreamBasicDescription); return 0;
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        *outDataSize = kSampleRateCount * sizeof(AudioStreamRangedDescription);
        return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Stream_GetPropertyData(const AudioObjectPropertyAddress *address, UInt32 inDataSize,
                                       UInt32 *outDataSize, void *outData) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = kAudioObjectClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = kAudioStreamClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyOwner:
        REQUIRE_SIZE(AudioObjectID);
        *(AudioObjectID *)outData = kObjectID_Device;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
    case kAudioObjectPropertyOwnedObjects:
        *outDataSize = 0;
        return 0;
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
    case kAudioStreamPropertyLatency: {
        REQUIRE_SIZE(UInt32);
        UInt32 value = 0;
        switch (address->mSelector) {
        case kAudioStreamPropertyIsActive:
            pthread_mutex_lock(&gStateMutex);
            value = gStreamActive ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            break;
        case kAudioStreamPropertyDirection: value = 0; break;  // output
        case kAudioStreamPropertyTerminalType: value = kAudioStreamTerminalTypeSpeaker; break;
        case kAudioStreamPropertyStartingChannel: value = 1; break;
        case kAudioStreamPropertyLatency: value = 0; break;  // all of it is reported on the device
        }
        *(UInt32 *)outData = value;
        *outDataSize = sizeof(UInt32);
        return 0;
    }
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
        if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        FillFormat((AudioStreamBasicDescription *)outData, CurrentSampleRate());
        *outDataSize = sizeof(AudioStreamBasicDescription);
        return 0;
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        AudioStreamRangedDescription formats[kSampleRateCount];
        for (size_t i = 0; i < kSampleRateCount; i++) {
            FillFormat(&formats[i].mFormat, kSampleRates[i]);
            formats[i].mSampleRateRange.mMinimum = kSampleRates[i];
            formats[i].mSampleRateRange.mMaximum = kSampleRates[i];
        }
        return CopyArray(formats, sizeof(AudioStreamRangedDescription), kSampleRateCount, inDataSize, outDataSize,
                         outData);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

// --- Controls

static Boolean Control_HasProperty(AudioObjectID object, const AudioObjectPropertyAddress *address) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioObjectPropertyOwnedObjects:
    case kAudioControlPropertyScope:
    case kAudioControlPropertyElement:
        return true;
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue:
    case kAudioLevelControlPropertyDecibelRange:
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        return object == kObjectID_Volume;
    case kAudioBooleanControlPropertyValue:
        return object == kObjectID_Mute;
    }
    return false;
}

static OSStatus Control_GetPropertyDataSize(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                            UInt32 *outDataSize) {
    if (!Control_HasProperty(object, address)) return kAudioHardwareUnknownPropertyError;
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass: *outDataSize = sizeof(AudioClassID); return 0;
    case kAudioObjectPropertyOwner: *outDataSize = sizeof(AudioObjectID); return 0;
    case kAudioObjectPropertyOwnedObjects: *outDataSize = 0; return 0;
    case kAudioControlPropertyScope: *outDataSize = sizeof(AudioObjectPropertyScope); return 0;
    case kAudioControlPropertyElement: *outDataSize = sizeof(AudioObjectPropertyElement); return 0;
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue:
    case kAudioLevelControlPropertyConvertScalarToDecibels:
    case kAudioLevelControlPropertyConvertDecibelsToScalar: *outDataSize = sizeof(Float32); return 0;
    case kAudioLevelControlPropertyDecibelRange: *outDataSize = sizeof(AudioValueRange); return 0;
    case kAudioBooleanControlPropertyValue: *outDataSize = sizeof(UInt32); return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Control_GetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                        UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (!Control_HasProperty(object, address)) return kAudioHardwareUnknownPropertyError;
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = object == kObjectID_Volume ? kAudioLevelControlClassID : kAudioBooleanControlClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyClass:
        REQUIRE_SIZE(AudioClassID);
        *(AudioClassID *)outData = object == kObjectID_Volume ? kAudioVolumeControlClassID : kAudioMuteControlClassID;
        *outDataSize = sizeof(AudioClassID);
        return 0;
    case kAudioObjectPropertyOwner:
        REQUIRE_SIZE(AudioObjectID);
        *(AudioObjectID *)outData = kObjectID_Device;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
    case kAudioObjectPropertyOwnedObjects:
        *outDataSize = 0;
        return 0;
    case kAudioControlPropertyScope:
        REQUIRE_SIZE(AudioObjectPropertyScope);
        *(AudioObjectPropertyScope *)outData = kAudioObjectPropertyScopeOutput;
        *outDataSize = sizeof(AudioObjectPropertyScope);
        return 0;
    case kAudioControlPropertyElement:
        REQUIRE_SIZE(AudioObjectPropertyElement);
        *(AudioObjectPropertyElement *)outData = kAudioObjectPropertyElementMain;
        *outDataSize = sizeof(AudioObjectPropertyElement);
        return 0;
    case kAudioLevelControlPropertyScalarValue:
    case kAudioLevelControlPropertyDecibelValue: {
        REQUIRE_SIZE(Float32);
        pthread_mutex_lock(&gStateMutex);
        Float32 scalar = gVolumeScalar;
        pthread_mutex_unlock(&gStateMutex);
        *(Float32 *)outData = address->mSelector == kAudioLevelControlPropertyScalarValue ? scalar : ScalarToDB(scalar);
        *outDataSize = sizeof(Float32);
        return 0;
    }
    case kAudioLevelControlPropertyDecibelRange: {
        REQUIRE_SIZE(AudioValueRange);
        AudioValueRange *range = (AudioValueRange *)outData;
        range->mMinimum = kVolumeMinDB;
        range->mMaximum = kVolumeMaxDB;
        *outDataSize = sizeof(AudioValueRange);
        return 0;
    }
    case kAudioLevelControlPropertyConvertScalarToDecibels:
        REQUIRE_SIZE(Float32);
        *(Float32 *)outData = ScalarToDB(*(Float32 *)outData);
        *outDataSize = sizeof(Float32);
        return 0;
    case kAudioLevelControlPropertyConvertDecibelsToScalar:
        REQUIRE_SIZE(Float32);
        *(Float32 *)outData = DBToScalar(*(Float32 *)outData);
        *outDataSize = sizeof(Float32);
        return 0;
    case kAudioBooleanControlPropertyValue:
        REQUIRE_SIZE(UInt32);
        pthread_mutex_lock(&gStateMutex);
        *(UInt32 *)outData = gMuted ? 1 : 0;
        pthread_mutex_unlock(&gStateMutex);
        *outDataSize = sizeof(UInt32);
        return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

// MARK: Property entry points

static Boolean TD_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                              const AudioObjectPropertyAddress *inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || !inAddress) return false;
    switch (inObjectID) {
    case kObjectID_PlugIn: return PlugIn_HasProperty(inAddress);
    case kObjectID_Device: return Device_HasProperty(inAddress);
    case kObjectID_Stream: return Stream_HasProperty(inAddress);
    case kObjectID_Volume:
    case kObjectID_Mute: return Control_HasProperty(inObjectID, inAddress);
    }
    return false;
}

static OSStatus TD_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                      pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                      Boolean *outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !outIsSettable) return kAudioHardwareIllegalOperationError;
    if (!TD_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    Boolean settable = false;
    switch (inObjectID) {
    case kObjectID_PlugIn: settable = inAddress->mSelector == kCustomPropertyConfig; break;
    case kObjectID_Device: settable = inAddress->mSelector == kAudioDevicePropertyNominalSampleRate; break;
    case kObjectID_Stream:
        settable = inAddress->mSelector == kAudioStreamPropertyIsActive ||
                   inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                   inAddress->mSelector == kAudioStreamPropertyPhysicalFormat;
        break;
    case kObjectID_Volume:
        settable = inAddress->mSelector == kAudioLevelControlPropertyScalarValue ||
                   inAddress->mSelector == kAudioLevelControlPropertyDecibelValue;
        break;
    case kObjectID_Mute: settable = inAddress->mSelector == kAudioBooleanControlPropertyValue; break;
    }
    *outIsSettable = settable;
    return kAudioHardwareNoError;
}

static OSStatus TD_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                       pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                       UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !outDataSize) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
    case kObjectID_PlugIn: return PlugIn_GetPropertyDataSize(inAddress, outDataSize);
    case kObjectID_Device:
        if (!Device_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
        return Device_GetPropertyDataSize(inAddress, outDataSize);
    case kObjectID_Stream: return Stream_GetPropertyDataSize(inAddress, outDataSize);
    case kObjectID_Volume:
    case kObjectID_Mute: return Control_GetPropertyDataSize(inObjectID, inAddress, outDataSize);
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus TD_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                   pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
                                   UInt32 *outDataSize, void *outData) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !outDataSize || (!outData && inDataSize > 0)) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
    case kObjectID_PlugIn:
        return PlugIn_GetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
    case kObjectID_Device:
        if (!Device_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
        return Device_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
    case kObjectID_Stream: return Stream_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
    case kObjectID_Volume:
    case kObjectID_Mute: return Control_GetPropertyData(inObjectID, inAddress, inDataSize, outDataSize, outData);
    }
    return kAudioHardwareBadObjectError;
}

/// A published device changes rate only through the host (which quiesces IO
/// and calls Perform); if the host refuses, the rate stays and the error goes
/// back to the caller. An unpublished device has no IO and changes right away.
static OSStatus RequestSampleRate(Float64 rate) {
    if (!IsSupportedRate(rate)) return kAudioDeviceUnsupportedFormatError;
    if (rate == CurrentSampleRate()) return kAudioHardwareNoError;
    pthread_mutex_lock(&gStateMutex);
    gPendingSampleRate = rate;
    bool published = gActive;
    pthread_mutex_unlock(&gStateMutex);
    if (published) {
        if (!gHost) return kAudioHardwareUnspecifiedError;
        return gHost->RequestDeviceConfigurationChange(gHost, kObjectID_Device, kChange_SampleRate, NULL);
    }
    SetSampleRate(rate);
    return kAudioHardwareNoError;
}

static OSStatus TD_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                   pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize,
                                   const void *inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!inAddress || !inData) return kAudioHardwareIllegalOperationError;

    switch (inObjectID) {
    case kObjectID_PlugIn:
        if (inAddress->mSelector != kCustomPropertyConfig) return kAudioHardwareUnknownPropertyError;
        if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        return ApplyConfig(*(const CFPropertyListRef *)inData);

    case kObjectID_Device:
        if (inAddress->mSelector != kAudioDevicePropertyNominalSampleRate) return kAudioHardwareUnknownPropertyError;
        if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        return RequestSampleRate(*(const Float64 *)inData);

    case kObjectID_Stream:
        switch (inAddress->mSelector) {
        case kAudioStreamPropertyIsActive: {
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            bool value = *(const UInt32 *)inData != 0;
            pthread_mutex_lock(&gStateMutex);
            bool changed = value != gStreamActive;
            gStreamActive = value;
            pthread_mutex_unlock(&gStateMutex);
            if (changed) {
                AudioObjectPropertyAddress changedAddress = Address(kAudioStreamPropertyIsActive);
                Notify(kObjectID_Stream, 1, &changedAddress);
            }
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            const AudioStreamBasicDescription *format = (const AudioStreamBasicDescription *)inData;
            AudioStreamBasicDescription expected;
            FillFormat(&expected, format->mSampleRate);
            if (format->mFormatID != expected.mFormatID || format->mChannelsPerFrame != expected.mChannelsPerFrame ||
                format->mBitsPerChannel != expected.mBitsPerChannel ||
                (format->mFormatFlags & kAudioFormatFlagIsFloat) == 0) {
                return kAudioDeviceUnsupportedFormatError;
            }
            return RequestSampleRate(format->mSampleRate);
        }
        }
        return kAudioHardwareUnknownPropertyError;

    case kObjectID_Volume: {
        if (inAddress->mSelector != kAudioLevelControlPropertyScalarValue &&
            inAddress->mSelector != kAudioLevelControlPropertyDecibelValue) {
            return kAudioHardwareUnknownPropertyError;
        }
        if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 value = *(const Float32 *)inData;
        Float32 scalar = inAddress->mSelector == kAudioLevelControlPropertyScalarValue ? value : DBToScalar(value);
        if (!(scalar >= 0.0f)) scalar = 0.0f;
        if (scalar > 1.0f) scalar = 1.0f;
        pthread_mutex_lock(&gStateMutex);
        bool changed = scalar != gVolumeScalar;
        gVolumeScalar = scalar;
        pthread_mutex_unlock(&gStateMutex);
        if (changed) {
            AudioObjectPropertyAddress addresses[] = {Address(kAudioLevelControlPropertyScalarValue),
                                                      Address(kAudioLevelControlPropertyDecibelValue)};
            Notify(kObjectID_Volume, 2, addresses);
        }
        return kAudioHardwareNoError;
    }

    case kObjectID_Mute: {
        if (inAddress->mSelector != kAudioBooleanControlPropertyValue) return kAudioHardwareUnknownPropertyError;
        if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        bool value = *(const UInt32 *)inData != 0;
        pthread_mutex_lock(&gStateMutex);
        bool changed = value != gMuted;
        gMuted = value;
        pthread_mutex_unlock(&gStateMutex);
        if (changed) {
            AudioObjectPropertyAddress changedAddress = Address(kAudioBooleanControlPropertyValue);
            Notify(kObjectID_Mute, 1, &changedAddress);
        }
        return kAudioHardwareNoError;
    }
    }
    return kAudioHardwareBadObjectError;
}

// MARK: IO

static OSStatus TD_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gIOMutex);
    if (gIOCount == UINT32_MAX) {
        pthread_mutex_unlock(&gIOMutex);
        return kAudioHardwareIllegalOperationError;
    }
    if (gIOCount == 0) {
        gNumberTimeStamps = 0;
        gAnchorHostTime = mach_absolute_time();
    }
    gIOCount++;
    pthread_mutex_unlock(&gIOMutex);
    return kAudioHardwareNoError;
}

static OSStatus TD_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gIOMutex);
    if (gIOCount == 0) {
        pthread_mutex_unlock(&gIOMutex);
        return kAudioHardwareIllegalOperationError;
    }
    gIOCount--;
    pthread_mutex_unlock(&gIOMutex);
    return kAudioHardwareNoError;
}

/// The device's clock is the host clock: one zero timestamp every
/// kZeroTimeStampPeriod frames since IO started.
static OSStatus TD_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                    UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gIOMutex);
    const UInt64 now = mach_absolute_time();
    const Float64 ticksPerPeriod = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    const UInt64 next = gAnchorHostTime + (UInt64)((Float64)(gNumberTimeStamps + 1) * ticksPerPeriod);
    if (next <= now) gNumberTimeStamps++;
    *outSampleTime = (Float64)(gNumberTimeStamps * kZeroTimeStampPeriod);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)gNumberTimeStamps * ticksPerPeriod);
    *outSeed = gTimelineSeed;
    pthread_mutex_unlock(&gIOMutex);
    return kAudioHardwareNoError;
}

static OSStatus TD_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                     UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo,
                                     Boolean *outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (outWillDo) *outWillDo = inOperationID == kAudioServerPlugInIOOperationWriteMix;
    if (outWillDoInPlace) *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus TD_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                    UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                    const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

/// The mix is discarded: ToneDown hears it through its process tap. While
/// probing, loud onsets are timestamped so tests can see exactly when a click
/// was presented to the device.
static OSStatus TD_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                 AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                                 UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo,
                                 void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inClientID; (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device || inStreamObjectID != kObjectID_Stream) return kAudioHardwareBadObjectError;
    if (inOperationID == kAudioServerPlugInIOOperationWriteMix && ioMainBuffer && inIOCycleInfo &&
        atomic_load_explicit(&gProbe, memory_order_relaxed)) {
        const Float32 *samples = (const Float32 *)ioMainBuffer;
        const Float64 ticksPerFrame = inIOCycleInfo->mDeviceHostTicksPerFrame > 0 ? inIOCycleInfo->mDeviceHostTicksPerFrame
                                                                                   : gHostTicksPerFrame;
        for (UInt32 i = 0; i < inIOBufferFrameSize; i++) {
            if (fabsf(samples[(size_t)i * kChannels]) < kProbeThreshold) continue;
            const UInt64 host = inIOCycleInfo->mOutputTime.mHostTime + (UInt64)((Float64)i * ticksPerFrame);
            // A new click only after 0.3 s of quiet.
            if (host > gProbeLastLoud + (UInt64)(0.3 * gHostTicksPerSecond)) {
                UInt32 n = atomic_load_explicit(&gProbeCount, memory_order_relaxed);
                atomic_store_explicit(&gProbeClicks[n % kProbeSlots], host, memory_order_relaxed);
                atomic_store_explicit(&gProbeCount, n + 1, memory_order_release);
            }
            gProbeLastLoud = host;
            break;
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus TD_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                  UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                  const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}
