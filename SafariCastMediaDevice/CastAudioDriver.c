#include "CastAudioDriver.h"

#if __has_include(<CoreAudio/AudioServerPlugIn.h>)
#include <TargetConditionals.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

//==================================================================================================
// Constants & Object IDs
//==================================================================================================

enum {
    kObjectID_PlugIn        = kAudioObjectPlugInObject, // 1
    kObjectID_Device        = 2,
    kObjectID_Stream_Output = 3
};

static const Float64 kSampleRate            = 48000.0;
static const UInt32  kChannelCount          = 2;
static const UInt32  kRingPeriodFrames      = 16384; // > 10923 minimum per AudioServerPlugIn.h
static const UInt32  kDeviceLatencyFrames   = 0;
static const UInt32  kSafetyOffsetFrames    = 512;

// Lock-free SPSC ring buffer storing interleaved Float32 samples (power-of-two capacity).
// Producer (CoreAudio realtime IO thread) ONLY writes gRingWriteIndex;
// Consumer (Swift drain loop) ONLY writes gRingReadIndex.
#define RING_CAPACITY_FLOATS (65536u)
#define RING_MASK            (RING_CAPACITY_FLOATS - 1u)

//==================================================================================================
// Driver State
//==================================================================================================

static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static AudioServerPlugInHostRef gHost = NULL;
static atomic_uint gRefCount = 1;

static CFStringRef gDeviceUID = NULL;
static CFStringRef gDeviceName = NULL;
static bool gIsRegistered = false;
static bool gDevicePresent = false;

static UInt32 gIOClientCount = 0;
static atomic_bool gIORunning = false;

// Atomic clock timeline parameters read from GetZeroTimeStamp() on CoreAudio realtime threads
static atomic_uint_fast64_t gAnchorHostTime = 0;
static atomic_uint_fast64_t gTimestampSeed = 1;
static atomic_uint_fast64_t gHostTicksPerFrameBits = 0;

static CastAudioDriverIOStateCallback gIOStateCallback = NULL;
static CastAudioDriverInterruptionCallback gInterruptionCallback = NULL;
static CastAudioDriverLogCallback gLogCallback = NULL;
static void *gCallbackContext = NULL;

// SPSC Lock-Free Ring Buffer
static float gRingBuffer[RING_CAPACITY_FLOATS];
static atomic_uint_fast32_t gRingWriteIndex = 0;
static atomic_uint_fast32_t gRingReadIndex = 0;

static inline uint64_t DoubleToBits(Float64 v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static inline Float64 BitsToDouble(uint64_t bits) {
    Float64 v = 0.0;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static void EnsureHostTicksPerFrameInitialized(void) {
    if (atomic_load_explicit(&gHostTicksPerFrameBits, memory_order_acquire) != 0) return;
    struct mach_timebase_info timebase;
    mach_timebase_info(&timebase);
    Float64 hostTicksPerSecond = ((Float64)timebase.denom / (Float64)timebase.numer) * 1.0e9;
    Float64 ticksPerFrame = hostTicksPerSecond / kSampleRate;
    atomic_store_explicit(&gHostTicksPerFrameBits, DoubleToBits(ticksPerFrame), memory_order_release);
}

static void DriverLog(const char *msg) {
    if (!msg) return;
    os_unfair_lock_lock(&gStateLock);
    CastAudioDriverLogCallback cb = gLogCallback;
    void *ctx = gCallbackContext;
    os_unfair_lock_unlock(&gStateLock);
    if (cb) {
        cb(msg, ctx);
    }
}

static bool IsDevicePresentLocked(void) {
    return gDevicePresent;
}

static bool IsDevicePresent(void) {
    os_unfair_lock_lock(&gStateLock);
    bool present = gDevicePresent;
    os_unfair_lock_unlock(&gStateLock);
    return present;
}

static void NotifyPlugInDeviceListChanged(void) {
    os_unfair_lock_lock(&gStateLock);
    AudioServerPlugInHostRef host = gHost;
    os_unfair_lock_unlock(&gStateLock);
    if (!host || !host->PropertiesChanged) return;

    AudioObjectPropertyAddress addrs[2] = {
        { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
        { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
    };
    host->PropertiesChanged(host, kObjectID_PlugIn, 2, addrs);
}

static AudioStreamBasicDescription MakeCanonicalOutputASBD(void) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate       = kSampleRate;
    asbd.mFormatID         = kAudioFormatLinearPCM;
    asbd.mFormatFlags      = kAudioFormatFlagsNativeFloatPacked;
    asbd.mBytesPerPacket   = kChannelCount * sizeof(Float32);
    asbd.mFramesPerPacket  = 1;
    asbd.mBytesPerFrame    = kChannelCount * sizeof(Float32);
    asbd.mChannelsPerFrame = kChannelCount;
    asbd.mBitsPerChannel   = 32;
    return asbd;
}

static inline void RingBufferReset(void) {
    atomic_store_explicit(&gRingReadIndex, 0, memory_order_relaxed);
    atomic_store_explicit(&gRingWriteIndex, 0, memory_order_release);
}

static inline void RingBufferPushRealtime(const float *samples, uint32_t floatCount) {
    if (!samples || floatCount < 2) return;
    floatCount &= ~1u; // Keep stereo L/R alignment

    uint32_t writeIdx  = atomic_load_explicit(&gRingWriteIndex, memory_order_relaxed);
    uint32_t readIdx   = atomic_load_explicit(&gRingReadIndex, memory_order_acquire);
    uint32_t used      = writeIdx - readIdx;
    if (used >= RING_CAPACITY_FLOATS - 2u) {
        return; // Ring full; drop without touching consumer's readIndex (strict SPSC safety)
    }

    uint32_t freeSpace = (RING_CAPACITY_FLOATS - 2u) - used;
    uint32_t toWrite   = (floatCount <= freeSpace ? floatCount : freeSpace) & ~1u;
    if (toWrite == 0) return;

    uint32_t pos        = writeIdx & RING_MASK;
    uint32_t firstChunk = RING_CAPACITY_FLOATS - pos;
    if (firstChunk >= toWrite) {
        memcpy(&gRingBuffer[pos], samples, (size_t)toWrite * sizeof(float));
    } else {
        memcpy(&gRingBuffer[pos], samples, (size_t)firstChunk * sizeof(float));
        memcpy(&gRingBuffer[0], samples + firstChunk, (size_t)(toWrite - firstChunk) * sizeof(float));
    }

    atomic_store_explicit(&gRingWriteIndex, writeIdx + toWrite, memory_order_release);
}

uint32_t CastAudioDriverReadFloatSamples(float *outBuffer, uint32_t maxFloatSamples) {
    if (!outBuffer || maxFloatSamples < 2) return 0;
    maxFloatSamples &= ~1u;

    uint32_t readIdx   = atomic_load_explicit(&gRingReadIndex, memory_order_relaxed);
    uint32_t writeIdx  = atomic_load_explicit(&gRingWriteIndex, memory_order_acquire);
    uint32_t available = writeIdx - readIdx;
    if (available == 0 || available > RING_CAPACITY_FLOATS) return 0;

    uint32_t toRead = (available < maxFloatSamples ? available : maxFloatSamples) & ~1u;
    if (toRead == 0) return 0;

    uint32_t pos        = readIdx & RING_MASK;
    uint32_t firstChunk = RING_CAPACITY_FLOATS - pos;
    if (firstChunk >= toRead) {
        memcpy(outBuffer, &gRingBuffer[pos], (size_t)toRead * sizeof(float));
    } else {
        memcpy(outBuffer, &gRingBuffer[pos], (size_t)firstChunk * sizeof(float));
        memcpy(outBuffer + firstChunk, &gRingBuffer[0], (size_t)(toRead - firstChunk) * sizeof(float));
    }

    atomic_store_explicit(&gRingReadIndex, readIdx + toRead, memory_order_release);
    return toRead;
}

void CastAudioDriverResetRingBuffer(void) {
    RingBufferReset();
}

bool CastAudioDriverIsIORunning(void) {
    return atomic_load_explicit(&gIORunning, memory_order_acquire);
}

static bool ClassMatchesQualifier(
    AudioClassID objectClass,
    AudioClassID objectBaseClass,
    UInt32 qualifierDataSize,
    const void *qualifierData
) {
    if (qualifierDataSize == 0 || qualifierData == NULL) {
        return true;
    }
    UInt32 count = qualifierDataSize / sizeof(AudioClassID);
    const AudioClassID *classes = (const AudioClassID *)qualifierData;
    for (UInt32 i = 0; i < count; ++i) {
        if (classes[i] == objectClass ||
            classes[i] == objectBaseClass ||
            classes[i] == kAudioObjectClassID) {
            return true;
        }
    }
    return false;
}

//==================================================================================================
// IUnknown Methods
//==================================================================================================

static AudioServerPlugInDriverInterface gDriverInterface;
static AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;

static HRESULT Driver_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    if (!outInterface) return E_POINTER;
    CFUUIDRef requestedUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (!requestedUUID) {
        *outInterface = NULL;
        return E_NOINTERFACE;
    }

    bool matches = CFEqual(requestedUUID, IUnknownUUID) ||
                   CFEqual(requestedUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requestedUUID);

    if (matches) {
        atomic_fetch_add(&gRefCount, 1);
        *outInterface = inDriver;
        return S_OK;
    }

    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG Driver_AddRef(void *inDriver) {
    (void)inDriver;
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG Driver_Release(void *inDriver) {
    (void)inDriver;
    unsigned int current = atomic_load(&gRefCount);
    while (current > 0) {
        if (atomic_compare_exchange_weak(&gRefCount, &current, current - 1)) {
            return current - 1;
        }
    }
    return 0;
}

//==================================================================================================
// Basic Driver Operations
//==================================================================================================

static OSStatus Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    os_unfair_lock_lock(&gStateLock);
    gHost = inHost;
    os_unfair_lock_unlock(&gStateLock);
    EnsureHostTicksPerFrameInitialized();
    DriverLog("Driver_Initialize called");
    return kAudioHardwareNoError;
}

static OSStatus Driver_CreateDevice(
    AudioServerPlugInDriverRef inDriver,
    CFDictionaryRef inDescription,
    const AudioServerPlugInClientInfo *inClientInfo,
    AudioObjectID *outDeviceObjectID
) {
    (void)inDriver;
    (void)inDescription;
    (void)inClientInfo;
    (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Driver_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver;
    (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Driver_AddDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo *inClientInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientInfo;
    return kAudioHardwareNoError;
}

static OSStatus Driver_RemoveDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo *inClientInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientInfo;
    return kAudioHardwareNoError;
}

static OSStatus Driver_PerformDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void *inChangeInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inChangeAction;
    (void)inChangeInfo;
    return kAudioHardwareNoError;
}

static OSStatus Driver_AbortDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void *inChangeInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inChangeAction;
    (void)inChangeInfo;
    return kAudioHardwareNoError;
}

//==================================================================================================
// Property Operations — PlugIn (Object ID 1)
//==================================================================================================

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress *inAddress) {
    if (inAddress->mScope != kAudioObjectPropertyScopeGlobal ||
        inAddress->mElement != kAudioObjectPropertyElementMain) {
        return false;
    }
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioPlugInPropertyBundleID:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            return true;
        default:
            return false;
    }
}

static OSStatus PlugIn_GetPropertyDataSize(
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 *outDataSize
) {
    if (!PlugIn_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyBundleID:
        case kAudioPlugInPropertyResourceBundle:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
            *outDataSize = (IsDevicePresent() && ClassMatchesQualifier(
                kAudioDeviceClassID, kAudioObjectClassID, inQualifierDataSize, inQualifierData
            )) ? sizeof(AudioObjectID) : 0;
            return kAudioHardwareNoError;
        case kAudioPlugInPropertyDeviceList:
            *outDataSize = IsDevicePresent() ? sizeof(AudioObjectID) : 0;
            return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PlugIn_GetPropertyData(
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 inDataSize,
    UInt32 *outDataSize,
    void *outData
) {
    if (!PlugIn_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioPlugInClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID *)outData = kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef *)outData = CFSTR("SafariCast");
            CFRetain(*(CFStringRef *)outData);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioPlugInPropertyBundleID: {
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            CFBundleRef mainBundle = CFBundleGetMainBundle();
            CFStringRef bundleID = mainBundle ? CFBundleGetIdentifier(mainBundle) : NULL;
            CFStringRef result = bundleID ? bundleID : CFSTR("com.ankur.safaricast.mediadevice");
            CFRetain(result);
            *(CFStringRef *)outData = result;
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }

        case kAudioObjectPropertyOwnedObjects:
            if (!IsDevicePresent() ||
                !ClassMatchesQualifier(kAudioDeviceClassID, kAudioObjectClassID, inQualifierDataSize, inQualifierData) ||
                inDataSize < sizeof(AudioObjectID)) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioPlugInPropertyDeviceList:
            if (!IsDevicePresent() || inDataSize < sizeof(AudioObjectID)) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            if (inQualifierDataSize < sizeof(CFStringRef) || !inQualifierData) {
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef requestedUID = *(const CFStringRef *)inQualifierData;
            AudioObjectID matched = kAudioObjectUnknown;
            os_unfair_lock_lock(&gStateLock);
            if (IsDevicePresentLocked() && requestedUID && gDeviceUID &&
                CFStringCompare(requestedUID, gDeviceUID, kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
                matched = kObjectID_Device;
            }
            os_unfair_lock_unlock(&gStateLock);
            *(AudioObjectID *)outData = matched;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID *)outData = kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioPlugInPropertyResourceBundle:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef *)outData = CFSTR("");
            CFRetain(*(CFStringRef *)outData);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
            *outDataSize = 0;
            return kAudioHardwareNoError;

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

//==================================================================================================
// Property Operations — Output Device (Object ID 2)
//==================================================================================================

static Boolean Device_HasProperty(const AudioObjectPropertyAddress *inAddress) {
    if (inAddress->mElement != kAudioObjectPropertyElementMain) {
        return false;
    }
    AudioObjectPropertyScope scope = inAddress->mScope;
    switch (inAddress->mSelector) {
        // Strictly Global scope properties
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyModelName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyWantsControlsRestored:
        case kAudioDevicePropertyWantsStreamFormatsRestored:
            return (scope == kAudioObjectPropertyScopeGlobal);

        // Strictly Output scope properties (we have NO input streams)
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
            return (scope == kAudioObjectPropertyScopeOutput);

        // Input / Output scoped properties
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
            return (scope == kAudioObjectPropertyScopeOutput ||
                    scope == kAudioObjectPropertyScopeInput ||
                    scope == kAudioObjectPropertyScopeGlobal);

        // Global / Input / Output object-list properties
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
        case kAudioObjectPropertyControlList:
            return (scope == kAudioObjectPropertyScopeGlobal ||
                    scope == kAudioObjectPropertyScopeInput ||
                    scope == kAudioObjectPropertyScopeOutput);

        default:
            return false;
    }
}

static OSStatus Device_GetPropertyDataSize(
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 *outDataSize
) {
    if (!Device_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
        case kAudioDevicePropertyRelatedDevices:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyName:
        case kAudioObjectPropertyModelName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwnedObjects:
            if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                *outDataSize = 0;
            } else {
                *outDataSize = ClassMatchesQualifier(
                    kAudioStreamClassID, kAudioObjectClassID, inQualifierDataSize, inQualifierData
                ) ? sizeof(AudioObjectID) : 0;
            }
            return kAudioHardwareNoError;

        case kAudioDevicePropertyStreams:
            *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0;
            return kAudioHardwareNoError;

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
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyWantsControlsRestored:
        case kAudioDevicePropertyWantsStreamFormatsRestored:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyNominalSampleRate:
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyAvailableNominalSampleRates:
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyPreferredChannelsForStereo:
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyPreferredChannelLayout:
            *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + 2 * sizeof(AudioChannelDescription));
            return kAudioHardwareNoError;

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyData(
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 inDataSize,
    UInt32 *outDataSize,
    void *outData
) {
    if (!Device_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioDeviceClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID *)outData = kObjectID_PlugIn;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyName:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            os_unfair_lock_lock(&gStateLock);
            *(CFStringRef *)outData = gDeviceName ? gDeviceName : CFSTR("Cast Speaker");
            CFRetain(*(CFStringRef *)outData);
            os_unfair_lock_unlock(&gStateLock);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyModelName:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef *)outData = CFSTR("Google Cast Speaker");
            CFRetain(*(CFStringRef *)outData);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef *)outData = CFSTR("Google Cast");
            CFRetain(*(CFStringRef *)outData);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            os_unfair_lock_lock(&gStateLock);
            *(CFStringRef *)outData = gDeviceUID ? gDeviceUID : CFSTR("");
            CFRetain(*(CFStringRef *)outData);
            os_unfair_lock_unlock(&gStateLock);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyModelUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *(CFStringRef *)outData = CFSTR("com.ankur.safaricast.cast-speaker");
            CFRetain(*(CFStringRef *)outData);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyTransportType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = kAudioDeviceTransportTypeRemoteStreaming;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyRelatedDevices:
            if (inDataSize < sizeof(AudioObjectID)) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockDomain:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceIsAlive:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceIsRunning:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = atomic_load_explicit(&gIORunning, memory_order_acquire) ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : kDeviceLatencyFrames;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwnedObjects:
            if (inAddress->mScope == kAudioObjectPropertyScopeInput ||
                !ClassMatchesQualifier(kAudioStreamClassID, kAudioObjectClassID, inQualifierDataSize, inQualifierData) ||
                inDataSize < sizeof(AudioObjectID)) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            *(AudioObjectID *)outData = kObjectID_Stream_Output;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyStreams:
            if (inAddress->mScope == kAudioObjectPropertyScopeInput || inDataSize < sizeof(AudioObjectID)) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            *(AudioObjectID *)outData = kObjectID_Stream_Output;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0;
            return kAudioHardwareNoError;

        case kAudioDevicePropertySafetyOffset:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : kSafetyOffsetFrames;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyNominalSampleRate:
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            *(Float64 *)outData = kSampleRate;
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyAvailableNominalSampleRates: {
            if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
            AudioValueRange range = { kSampleRate, kSampleRate };
            *(AudioValueRange *)outData = range;
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyWantsControlsRestored:
        case kAudioDevicePropertyWantsStreamFormatsRestored:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyZeroTimeStampPeriod:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = kRingPeriodFrames;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockAlgorithm:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = kAudioDeviceClockAlgorithmRaw;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockIsStable:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyPreferredChannelsForStereo:
            if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            ((UInt32 *)outData)[0] = 1;
            ((UInt32 *)outData)[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 requiredSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + 2 * sizeof(AudioChannelDescription));
            if (inDataSize < requiredSize) return kAudioHardwareBadPropertySizeError;
            AudioChannelLayout *layout = (AudioChannelLayout *)outData;
            memset(layout, 0, requiredSize);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout->mNumberChannelDescriptions = 2;
            layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *outDataSize = requiredSize;
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

//==================================================================================================
// Property Operations — Output Stream (Object ID 3)
//==================================================================================================

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress *inAddress) {
    if (inAddress->mScope != kAudioObjectPropertyScopeGlobal ||
        inAddress->mElement != kAudioObjectPropertyElementMain) {
        return false;
    }
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyCustomPropertyInfoList:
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
        default:
            return false;
    }
}

static OSStatus Stream_GetPropertyDataSize(const AudioObjectPropertyAddress *inAddress, UInt32 *outDataSize) {
    if (!Stream_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outDataSize = sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyData(
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inDataSize,
    UInt32 *outDataSize,
    void *outData
) {
    if (!Stream_HasProperty(inAddress)) return kAudioHardwareUnknownPropertyError;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *(AudioClassID *)outData = kAudioStreamClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *(AudioObjectID *)outData = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0;
            return kAudioHardwareNoError;

        case kAudioStreamPropertyIsActive:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyDirection:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 0; // 0 = Output
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyTerminalType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = kAudioStreamTerminalTypeSpeaker;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyStartingChannel:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *(UInt32 *)outData = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            *(AudioStreamBasicDescription *)outData = MakeCanonicalOutputASBD();
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            if (inDataSize < sizeof(AudioStreamRangedDescription)) return kAudioHardwareBadPropertySizeError;
            AudioStreamRangedDescription ranged;
            ranged.mFormat = MakeCanonicalOutputASBD();
            ranged.mSampleRateRange.mMinimum = kSampleRate;
            ranged.mSampleRateRange.mMaximum = kSampleRate;
            *(AudioStreamRangedDescription *)outData = ranged;
            *outDataSize = sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

//==================================================================================================
// Property Dispatchers
//==================================================================================================

static Boolean Driver_HasProperty(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress
) {
    (void)inDriver;
    (void)inClientProcessID;
    if (!inAddress) return false;
    switch (inObjectID) {
        case kObjectID_PlugIn:        return PlugIn_HasProperty(inAddress);
        case kObjectID_Device:        return Device_HasProperty(inAddress);
        case kObjectID_Stream_Output: return Stream_HasProperty(inAddress);
        default:                      return false;
    }
}

static OSStatus Driver_IsPropertySettable(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    Boolean *outIsSettable
) {
    (void)inDriver;
    (void)inClientProcessID;
    if (!inAddress || !outIsSettable) return kAudioHardwareIllegalOperationError;
    if (!Driver_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        *outIsSettable = false;
        return kAudioHardwareUnknownPropertyError;
    }
    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        *outIsSettable = true;
        return kAudioHardwareNoError;
    }
    if (inObjectID == kObjectID_Stream_Output &&
        (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
         inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        *outIsSettable = true;
        return kAudioHardwareNoError;
    }
    *outIsSettable = false;
    return kAudioHardwareNoError;
}

static OSStatus Driver_GetPropertyDataSize(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 *outDataSize
) {
    (void)inDriver;
    (void)inClientProcessID;
    if (!inAddress || !outDataSize) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_GetPropertyDataSize(inAddress, inQualifierDataSize, inQualifierData, outDataSize);
        case kObjectID_Device:
            return Device_GetPropertyDataSize(inAddress, inQualifierDataSize, inQualifierData, outDataSize);
        case kObjectID_Stream_Output:
            return Stream_GetPropertyDataSize(inAddress, outDataSize);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus Driver_GetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 inDataSize,
    UInt32 *outDataSize,
    void *outData
) {
    (void)inDriver;
    (void)inClientProcessID;
    if (!inAddress || !outDataSize || (!outData && inDataSize > 0)) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_GetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
        case kObjectID_Device:
            return Device_GetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
        case kObjectID_Stream_Output:
            return Stream_GetPropertyData(inAddress, inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus Driver_SetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress *inAddress,
    UInt32 inQualifierDataSize,
    const void *inQualifierData,
    UInt32 inDataSize,
    const void *inData
) {
    (void)inDriver;
    (void)inClientProcessID;
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (!inAddress || !inData) return kAudioHardwareIllegalOperationError;
    if (!Driver_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 requested = *(const Float64 *)inData;
        return (requested == kSampleRate) ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }

    if (inObjectID == kObjectID_Stream_Output &&
        (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
         inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *req = (const AudioStreamBasicDescription *)inData;
        AudioStreamBasicDescription expected = MakeCanonicalOutputASBD();
        bool matches = (req->mSampleRate == expected.mSampleRate) &&
                       (req->mFormatID == expected.mFormatID) &&
                       (req->mFormatFlags == expected.mFormatFlags) &&
                       (req->mBytesPerPacket == expected.mBytesPerPacket) &&
                       (req->mFramesPerPacket == expected.mFramesPerPacket) &&
                       (req->mBytesPerFrame == expected.mBytesPerFrame) &&
                       (req->mChannelsPerFrame == expected.mChannelsPerFrame) &&
                       (req->mBitsPerChannel == expected.mBitsPerChannel);
        return matches ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }

    return kAudioHardwareUnsupportedOperationError;
}

//==================================================================================================
// IO Operations
//==================================================================================================

static OSStatus Driver_StartIO(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID
) {
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    CastAudioDriverIOStateCallback cb = NULL;
    void *ctx = NULL;
    bool didStart = false;

    EnsureHostTicksPerFrameInitialized();

    os_unfair_lock_lock(&gStateLock);
    if (gIOClientCount == 0) {
        atomic_store_explicit(&gAnchorHostTime, mach_absolute_time(), memory_order_release);
        atomic_fetch_add_explicit(&gTimestampSeed, 1, memory_order_acq_rel);
        RingBufferReset();
        atomic_store_explicit(&gIORunning, true, memory_order_release);
        didStart = true;
        cb = gIOStateCallback;
        ctx = gCallbackContext;
    }
    gIOClientCount += 1;
    os_unfair_lock_unlock(&gStateLock);

    if (didStart && cb) {
        cb(true, ctx);
    }
    return kAudioHardwareNoError;
}

static OSStatus Driver_StopIO(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID
) {
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    CastAudioDriverIOStateCallback cb = NULL;
    void *ctx = NULL;
    bool didStop = false;

    os_unfair_lock_lock(&gStateLock);
    if (gIOClientCount > 0) {
        gIOClientCount -= 1;
        if (gIOClientCount == 0) {
            atomic_store_explicit(&gIORunning, false, memory_order_release);
            didStop = true;
            cb = gIOStateCallback;
            ctx = gCallbackContext;
        }
    }
    os_unfair_lock_unlock(&gStateLock);

    if (didStop && cb) {
        cb(false, ctx);
    }
    return kAudioHardwareNoError;
}

static OSStatus Driver_GetZeroTimeStamp(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    Float64 *outSampleTime,
    UInt64 *outHostTime,
    UInt64 *outSeed
) {
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (!outSampleTime || !outHostTime || !outSeed) return kAudioHardwareIllegalOperationError;

    UInt64 now         = mach_absolute_time();
    UInt64 seed        = atomic_load_explicit(&gTimestampSeed, memory_order_acquire);
    UInt64 anchor      = atomic_load_explicit(&gAnchorHostTime, memory_order_acquire);
    Float64 ticksFrame = BitsToDouble(atomic_load_explicit(&gHostTicksPerFrameBits, memory_order_acquire));
    Float64 ticksRing  = ticksFrame * (Float64)kRingPeriodFrames;

    if (ticksRing <= 0.0 || anchor == 0 || now < anchor) {
        *outSampleTime = 0.0;
        *outHostTime = anchor ? anchor : now;
        *outSeed = seed;
        return kAudioHardwareNoError;
    }

    UInt64 elapsedTicks = now - anchor;
    UInt64 ringCycles = (UInt64)((Float64)elapsedTicks / ticksRing);

    *outSampleTime = (Float64)(ringCycles * (UInt64)kRingPeriodFrames);
    *outHostTime = anchor + (UInt64)((Float64)ringCycles * ticksRing);
    *outSeed = seed;
    return kAudioHardwareNoError;
}

static OSStatus Driver_WillDoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    Boolean *outWillDo,
    Boolean *outWillDoInPlace
) {
    (void)inDriver;
    (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (!outWillDo || !outWillDoInPlace) return kAudioHardwareIllegalOperationError;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        *outWillDo = true;
        *outWillDoInPlace = true;
    } else {
        *outWillDo = false;
        *outWillDoInPlace = true;
    }
    return kAudioHardwareNoError;
}

static OSStatus Driver_BeginIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo *inIOCycleInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus Driver_DoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    AudioObjectID inStreamObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo *inIOCycleInfo,
    void *ioMainBuffer,
    void *ioSecondaryBuffer
) {
    (void)inDriver;
    (void)inClientID;
    (void)inIOCycleInfo;
    (void)ioSecondaryBuffer;

    if (inDeviceObjectID != kObjectID_Device || inStreamObjectID != kObjectID_Stream_Output) {
        return kAudioHardwareBadObjectError;
    }

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix &&
        ioMainBuffer != NULL &&
        inIOBufferFrameSize > 0 &&
        atomic_load_explicit(&gIORunning, memory_order_acquire)) {
        RingBufferPushRealtime((const float *)ioMainBuffer, inIOBufferFrameSize * kChannelCount);
    }

    return kAudioHardwareNoError;
}

static OSStatus Driver_EndIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo *inIOCycleInfo
) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

//==================================================================================================
// Vtable & Public Registration Entry Points
//==================================================================================================

static AudioServerPlugInDriverInterface gDriverInterface = {
    ._reserved                         = NULL,
    .QueryInterface                    = Driver_QueryInterface,
    .AddRef                            = Driver_AddRef,
    .Release                           = Driver_Release,
    .Initialize                        = Driver_Initialize,
    .CreateDevice                      = Driver_CreateDevice,
    .DestroyDevice                     = Driver_DestroyDevice,
    .AddDeviceClient                   = Driver_AddDeviceClient,
    .RemoveDeviceClient                = Driver_RemoveDeviceClient,
    .PerformDeviceConfigurationChange  = Driver_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange    = Driver_AbortDeviceConfigurationChange,
    .HasProperty                       = Driver_HasProperty,
    .IsPropertySettable                = Driver_IsPropertySettable,
    .GetPropertyDataSize               = Driver_GetPropertyDataSize,
    .GetPropertyData                   = Driver_GetPropertyData,
    .SetPropertyData                   = Driver_SetPropertyData,
    .StartIO                           = Driver_StartIO,
    .StopIO                            = Driver_StopIO,
    .GetZeroTimeStamp                  = Driver_GetZeroTimeStamp,
    .WillDoIOOperation                 = Driver_WillDoIOOperation,
    .BeginIOOperation                  = Driver_BeginIOOperation,
    .DoIOOperation                     = Driver_DoIOOperation,
    .EndIOOperation                    = Driver_EndIOOperation
};

OSStatus CastAudioDriverRegister(
    const char *deviceUID,
    const char *deviceName,
    CastAudioDriverIOStateCallback ioStateCallback,
    CastAudioDriverInterruptionCallback interruptionCallback,
    CastAudioDriverLogCallback logCallback,
    void *callbackContext
) {
    if (!deviceUID || !deviceName) return kAudioHardwareIllegalOperationError;

    EnsureHostTicksPerFrameInitialized();

    os_unfair_lock_lock(&gStateLock);
    if (gDeviceUID) { CFRelease(gDeviceUID); gDeviceUID = NULL; }
    if (gDeviceName) { CFRelease(gDeviceName); gDeviceName = NULL; }

    gDeviceUID = CFStringCreateWithCString(kCFAllocatorDefault, deviceUID, kCFStringEncodingUTF8);
    gDeviceName = CFStringCreateWithCString(kCFAllocatorDefault, deviceName, kCFStringEncodingUTF8);
    gIOStateCallback = ioStateCallback;
    gInterruptionCallback = interruptionCallback;
    gLogCallback = logCallback;
    gCallbackContext = callbackContext;
    gIOClientCount = 0;
    gDevicePresent = true;
    bool alreadyRegistered = gIsRegistered;
    bool wasIORunning = atomic_exchange_explicit(&gIORunning, false, memory_order_acq_rel);
    atomic_store(&gRefCount, 1);
    if (!wasIORunning) {
        RingBufferReset();
    }
    os_unfair_lock_unlock(&gStateLock);

    if (alreadyRegistered) {
        NotifyPlugInDeviceListChanged();
        return noErr;
    }

#if !TARGET_OS_SIMULATOR
    OSStatus status = AudioServerPlugInRegisterMediaDeviceExtension(&gDriverInterfacePtr, ^{
        CastAudioDriverInterruptionCallback cb = NULL;
        void *ctx = NULL;
        os_unfair_lock_lock(&gStateLock);
        gIsRegistered = false;
        gDevicePresent = false;
        gHost = NULL;
        atomic_store_explicit(&gIORunning, false, memory_order_release);
        cb = gInterruptionCallback;
        ctx = gCallbackContext;
        os_unfair_lock_unlock(&gStateLock);
        if (cb) {
            cb(ctx);
        }
    });
#else
    OSStatus status = kAudioHardwareUnsupportedOperationError;
#endif

    os_unfair_lock_lock(&gStateLock);
    gIsRegistered = (status == noErr);
    if (!gIsRegistered) {
        gDevicePresent = false;
    }
    os_unfair_lock_unlock(&gStateLock);

    return status;
}

OSStatus CastAudioDriverUnregister(void) {
    os_unfair_lock_lock(&gStateLock);
    bool wasRegistered = gIsRegistered;
    gDevicePresent = false;
    gIOClientCount = 0;
    gIOStateCallback = NULL;
    gInterruptionCallback = NULL;
    gLogCallback = NULL;
    gCallbackContext = NULL;
    atomic_store_explicit(&gIORunning, false, memory_order_release);
    os_unfair_lock_unlock(&gStateLock);

    // Do NOT call AudioServerPlugInRegisterMediaDeviceExtension(NULL, NULL):
    // on iOS 27.2.1 CoreAudio's -[Core_Audio_Driver has_property:reply:] races with
    // register_new_driver(NULL) and dereferences a NULL driver interface (SIGSEGV).
    // Instead keep the plugin interface registered and announce an empty device list.
    if (wasRegistered) {
        NotifyPlugInDeviceListChanged();
    }
    return noErr;
}
#else
OSStatus CastAudioDriverRegister(
    const char *deviceUID,
    const char *deviceName,
    CastAudioDriverIOStateCallback ioStateCallback,
    CastAudioDriverInterruptionCallback interruptionCallback,
    CastAudioDriverLogCallback logCallback,
    void *callbackContext
) {
    (void)deviceUID; (void)deviceName; (void)ioStateCallback;
    (void)interruptionCallback; (void)logCallback; (void)callbackContext;
    return -50;
}

OSStatus CastAudioDriverUnregister(void) { return noErr; }
uint32_t CastAudioDriverReadFloatSamples(float *outBuffer, uint32_t maxFloatSamples) {
    (void)outBuffer; (void)maxFloatSamples; return 0;
}
void CastAudioDriverResetRingBuffer(void) {}
bool CastAudioDriverIsIORunning(void) { return false; }
#endif
