// Submix Mic: a virtual microphone.
//
// A Core Audio server plug-in that publishes one device with a stereo output and a stereo
// input. Whatever is played to the output comes back out of the input, so Submix can play a
// mix into it and any other app can pick "Submix Mic" as its microphone.
//
// The plug-in is loaded by the system's audio server, not by Submix. It has no settings and
// keeps no files: 48 kHz, two channels, 32-bit float.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stddef.h>
#include <string.h>

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Device = 2,
    kObjectID_StreamInput = 3,
    kObjectID_StreamOutput = 4,
};

#define kDeviceName         "Submix Mic"
#define kDeviceUID          "SubmixMic_UID"
#define kDeviceModelUID     "SubmixMic_ModelUID"
#define kManufacturer       "Submix"
#define kSampleRate         48000.0
#define kChannels           2
#define kBytesPerFrame      (kChannels * sizeof(Float32))
#define kZeroTimeStampPeriod 16384          // frames between the timestamps the host is given
#define kRingFrames         65536           // loopback store, a power of two

static AudioServerPlugInHostRef gHost = NULL;
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gRefCount = 0;
static UInt32 gIOClients = 0;
static Float64 gHostTicksPerFrame = 0;
static UInt64 gAnchorHostTime = 0;
static UInt64 gTimeStampCount = 0;
static Boolean gInputActive = true;
static Boolean gOutputActive = true;
static Float32 gRing[kRingFrames * kChannels];

// MARK: - Plumbing

static AudioServerPlugInDriverInterface gInterface;
static AudioServerPlugInDriverInterface* gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

static HRESULT SM_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) return kAudioHardwareBadObjectError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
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

static ULONG SM_AddRef(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    ULONG n = ++gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return n;
}

static ULONG SM_Release(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    if (gRefCount > 0) --gRefCount;
    ULONG n = gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return n;
}

static OSStatus SM_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = inHost;
    struct mach_timebase_info timebase;
    mach_timebase_info(&timebase);
    Float64 ticksPerSecond = 1000000000.0 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerFrame = ticksPerSecond / kSampleRate;
    return 0;
}

static OSStatus SM_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus SM_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus SM_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   const AudioServerPlugInClientInfo* inClientInfo) {
    return 0;
}

static OSStatus SM_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                      const AudioServerPlugInClientInfo* inClientInfo) {
    return 0;
}

static OSStatus SM_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                    UInt64 inChangeAction, void* inChangeInfo) {
    return 0;
}

static OSStatus SM_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                  UInt64 inChangeAction, void* inChangeInfo) {
    return 0;
}

// MARK: - Properties

static AudioStreamBasicDescription SM_Format(void) {
    AudioStreamBasicDescription f;
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = kBytesPerFrame;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = kBytesPerFrame;
    f.mChannelsPerFrame = kChannels;
    f.mBitsPerChannel = 32;
    f.mReserved = 0;
    return f;
}

// One value of a fixed type. With no buffer, only the size is reported.
#define RETURN(type, value) do { \
        *outSize = sizeof(type); \
        if (outData != NULL) { \
            if (inSize < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
            *((type*)outData) = (value); \
        } \
        return 0; \
    } while (0)

// A list of object IDs, cut to what fits in the caller's buffer.
static OSStatus SM_ReturnIDs(const AudioObjectID* ids, UInt32 count, UInt32 inSize, UInt32* outSize, void* outData) {
    if (outData == NULL) {
        *outSize = count * sizeof(AudioObjectID);
        return 0;
    }
    UInt32 n = inSize / sizeof(AudioObjectID);
    if (n > count) n = count;
    if (n > 0) memcpy(outData, ids, n * sizeof(AudioObjectID));
    *outSize = n * sizeof(AudioObjectID);
    return 0;
}

static OSStatus SM_StreamIDs(AudioObjectPropertyScope scope, UInt32 inSize, UInt32* outSize, void* outData) {
    AudioObjectID ids[2];
    UInt32 count = 0;
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeInput) ids[count++] = kObjectID_StreamInput;
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeOutput) ids[count++] = kObjectID_StreamOutput;
    return SM_ReturnIDs(ids, count, inSize, outSize, outData);
}

// Every property of every object. Called with outData NULL to ask "does it exist, how big".
static OSStatus SM_Property(AudioObjectID inObjectID, const AudioObjectPropertyAddress* inAddress,
                            UInt32 inQualifierSize, const void* inQualifier,
                            UInt32 inSize, UInt32* outSize, void* outData) {
    const AudioObjectPropertySelector selector = inAddress->mSelector;
    const AudioObjectPropertyScope scope = inAddress->mScope;

    if (inObjectID == kObjectID_PlugIn) {
        static const AudioObjectID device[] = { kObjectID_Device };
        switch (selector) {
            case kAudioObjectPropertyBaseClass:     RETURN(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass:         RETURN(AudioClassID, kAudioPlugInClassID);
            case kAudioObjectPropertyOwner:         RETURN(AudioObjectID, kAudioObjectUnknown);
            case kAudioObjectPropertyManufacturer:  RETURN(CFStringRef, CFSTR(kManufacturer));
            case kAudioPlugInPropertyResourceBundle: RETURN(CFStringRef, CFSTR(""));
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:    return SM_ReturnIDs(device, 1, inSize, outSize, outData);
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                AudioObjectID found = kAudioObjectUnknown;
                if (outData != NULL) {
                    if (inQualifierSize != sizeof(CFStringRef) || inQualifier == NULL) return kAudioHardwareBadPropertySizeError;
                    CFStringRef uid = *((const CFStringRef*)inQualifier);
                    if (uid != NULL && CFStringCompare(uid, CFSTR(kDeviceUID), 0) == kCFCompareEqualTo) found = kObjectID_Device;
                }
                RETURN(AudioObjectID, found);
            }
        }
        return kAudioHardwareUnknownPropertyError;
    }

    if (inObjectID == kObjectID_Device) {
        static const AudioObjectID self[] = { kObjectID_Device };
        switch (selector) {
            case kAudioObjectPropertyBaseClass:     RETURN(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass:         RETURN(AudioClassID, kAudioDeviceClassID);
            case kAudioObjectPropertyOwner:         RETURN(AudioObjectID, kObjectID_PlugIn);
            case kAudioObjectPropertyName:          RETURN(CFStringRef, CFSTR(kDeviceName));
            case kAudioObjectPropertyManufacturer:  RETURN(CFStringRef, CFSTR(kManufacturer));
            case kAudioDevicePropertyDeviceUID:     RETURN(CFStringRef, CFSTR(kDeviceUID));
            case kAudioDevicePropertyModelUID:      RETURN(CFStringRef, CFSTR(kDeviceModelUID));
            case kAudioDevicePropertyTransportType: RETURN(UInt32, kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyRelatedDevices: return SM_ReturnIDs(self, 1, inSize, outSize, outData);
            case kAudioDevicePropertyClockDomain:   RETURN(UInt32, 0);
            case kAudioDevicePropertyDeviceIsAlive: RETURN(UInt32, 1);
            case kAudioDevicePropertyDeviceIsRunning: {
                pthread_mutex_lock(&gStateMutex);
                UInt32 running = gIOClients > 0 ? 1 : 0;
                pthread_mutex_unlock(&gStateMutex);
                RETURN(UInt32, running);
            }
            // A microphone to the rest of the system: it can be the default input, never the default output.
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                RETURN(UInt32, scope == kAudioObjectPropertyScopeInput ? 1 : 0);
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN(UInt32, 0);
            case kAudioDevicePropertyLatency:       RETURN(UInt32, 0);
            case kAudioDevicePropertySafetyOffset:  RETURN(UInt32, 0);
            case kAudioDevicePropertyIsHidden:      RETURN(UInt32, 0);
            case kAudioDevicePropertyZeroTimeStampPeriod: RETURN(UInt32, kZeroTimeStampPeriod);
            case kAudioDevicePropertyNominalSampleRate: RETURN(Float64, kSampleRate);
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                AudioValueRange range = { kSampleRate, kSampleRate };
                RETURN(AudioValueRange, range);
            }
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:       return SM_StreamIDs(scope, inSize, outSize, outData);
            case kAudioObjectPropertyControlList:   return SM_ReturnIDs(NULL, 0, inSize, outSize, outData);
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                *outSize = 2 * sizeof(UInt32);
                if (outData != NULL) {
                    if (inSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    ((UInt32*)outData)[0] = 1;
                    ((UInt32*)outData)[1] = 2;
                }
                return 0;
            }
            case kAudioDevicePropertyPreferredChannelLayout: {
                UInt32 size = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription));
                *outSize = size;
                if (outData != NULL) {
                    if (inSize < size) return kAudioHardwareBadPropertySizeError;
                    AudioChannelLayout* layout = (AudioChannelLayout*)outData;
                    memset(layout, 0, size);
                    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                    layout->mNumberChannelDescriptions = kChannels;
                    layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                }
                return 0;
            }
        }
        return kAudioHardwareUnknownPropertyError;
    }

    if (inObjectID == kObjectID_StreamInput || inObjectID == kObjectID_StreamOutput) {
        const Boolean isInput = inObjectID == kObjectID_StreamInput;
        switch (selector) {
            case kAudioObjectPropertyBaseClass:     RETURN(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass:         RETURN(AudioClassID, kAudioStreamClassID);
            case kAudioObjectPropertyOwner:         RETURN(AudioObjectID, kObjectID_Device);
            case kAudioObjectPropertyName:          RETURN(CFStringRef, CFSTR(kDeviceName));
            case kAudioObjectPropertyOwnedObjects:  return SM_ReturnIDs(NULL, 0, inSize, outSize, outData);
            case kAudioStreamPropertyIsActive: {
                pthread_mutex_lock(&gStateMutex);
                UInt32 active = (isInput ? gInputActive : gOutputActive) ? 1 : 0;
                pthread_mutex_unlock(&gStateMutex);
                RETURN(UInt32, active);
            }
            case kAudioStreamPropertyDirection:     RETURN(UInt32, isInput ? 1 : 0);
            case kAudioStreamPropertyTerminalType:
                RETURN(UInt32, isInput ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
            case kAudioStreamPropertyStartingChannel: RETURN(UInt32, 1);
            case kAudioStreamPropertyLatency:       RETURN(UInt32, 0);
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat: RETURN(AudioStreamBasicDescription, SM_Format());
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: {
                AudioStreamRangedDescription ranged;
                ranged.mFormat = SM_Format();
                ranged.mSampleRateRange.mMinimum = kSampleRate;
                ranged.mSampleRateRange.mMaximum = kSampleRate;
                RETURN(AudioStreamRangedDescription, ranged);
            }
        }
        return kAudioHardwareUnknownPropertyError;
    }

    return kAudioHardwareBadObjectError;
}

static Boolean SM_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientPID,
                              const AudioObjectPropertyAddress* inAddress) {
    if (inDriver != gDriverRef || inAddress == NULL) return false;
    UInt32 size = 0;
    return SM_Property(inObjectID, inAddress, 0, NULL, 0, &size, NULL) == 0;
}

static Boolean SM_Settable(AudioObjectID inObjectID, AudioObjectPropertySelector selector) {
    if (inObjectID == kObjectID_Device) return selector == kAudioDevicePropertyNominalSampleRate;
    if (inObjectID == kObjectID_StreamInput || inObjectID == kObjectID_StreamOutput) {
        return selector == kAudioStreamPropertyIsActive || selector == kAudioStreamPropertyVirtualFormat
            || selector == kAudioStreamPropertyPhysicalFormat;
    }
    return false;
}

static OSStatus SM_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientPID,
                                      const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outIsSettable == NULL) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus status = SM_Property(inObjectID, inAddress, 0, NULL, 0, &size, NULL);
    if (status != 0) return status;
    *outIsSettable = SM_Settable(inObjectID, inAddress->mSelector);
    return 0;
}

static OSStatus SM_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientPID,
                                       const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize,
                                       const void* inQualifierData, UInt32* outDataSize) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL) return kAudioHardwareIllegalOperationError;
    return SM_Property(inObjectID, inAddress, inQualifierDataSize, inQualifierData, 0, outDataSize, NULL);
}

static OSStatus SM_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientPID,
                                   const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize,
                                   const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL || outData == NULL) return kAudioHardwareIllegalOperationError;
    return SM_Property(inObjectID, inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
}

// The format is fixed, so setting it only succeeds when it asks for what is already there.
static OSStatus SM_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientPID,
                                   const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize,
                                   const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || inData == NULL) return kAudioHardwareIllegalOperationError;
    if (!SM_Settable(inObjectID, inAddress->mSelector)) return kAudioHardwareUnsupportedOperationError;
    switch (inAddress->mSelector) {
        case kAudioDevicePropertyNominalSampleRate:
            if (inDataSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            return *((const Float64*)inData) == kSampleRate ? 0 : kAudioDeviceUnsupportedFormatError;
        case kAudioStreamPropertyIsActive:
            if (inDataSize != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            if (inObjectID == kObjectID_StreamInput) gInputActive = *((const UInt32*)inData) != 0;
            else gOutputActive = *((const UInt32*)inData) != 0;
            pthread_mutex_unlock(&gStateMutex);
            return 0;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            const AudioStreamBasicDescription* f = (const AudioStreamBasicDescription*)inData;
            AudioStreamBasicDescription mine = SM_Format();
            Boolean same = f->mSampleRate == mine.mSampleRate && f->mFormatID == mine.mFormatID
                && f->mChannelsPerFrame == mine.mChannelsPerFrame && f->mBitsPerChannel == mine.mBitsPerChannel
                && (f->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            return same ? 0 : kAudioDeviceUnsupportedFormatError;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

// MARK: - IO

static OSStatus SM_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClients == 0) {
        gTimeStampCount = 0;
        gAnchorHostTime = mach_absolute_time();
        memset(gRing, 0, sizeof(gRing));
    }
    ++gIOClients;
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus SM_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClients > 0) --gIOClients;
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

// The device has no hardware clock, so its time is the host clock counted in whole periods.
static OSStatus SM_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                    Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 next = gAnchorHostTime + (UInt64)((Float64)(gTimeStampCount + 1) * ticksPerPeriod);
    if (next <= now) ++gTimeStampCount;
    *outSampleTime = (Float64)(gTimeStampCount * kZeroTimeStampPeriod);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)gTimeStampCount * ticksPerPeriod);
    *outSeed = 1;
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus SM_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                     UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    Boolean will = inOperationID == kAudioServerPlugInIOOperationReadInput
                || inOperationID == kAudioServerPlugInIOOperationWriteMix;
    if (outWillDo != NULL) *outWillDo = will;
    if (outWillDoInPlace != NULL) *outWillDoInPlace = true;
    return 0;
}

static OSStatus SM_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                    UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                    const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    return 0;
}

// The loopback. Output is stored at its sample time; input is read back from its own sample
// time, which reaches the same spot a moment later. What has been read is wiped, so the
// microphone goes quiet when nothing is playing into it instead of repeating old sound.
static OSStatus SM_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                 AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                                 UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                 void* ioMainBuffer, void* ioSecondaryBuffer) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (ioMainBuffer == NULL || inIOCycleInfo == NULL) return 0;
    Float32* buffer = (Float32*)ioMainBuffer;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix && inStreamObjectID == kObjectID_StreamOutput) {
        UInt64 at = (UInt64)inIOCycleInfo->mOutputTime.mSampleTime;
        for (UInt32 i = 0; i < inIOBufferFrameSize; ++i) {
            UInt64 slot = ((at + i) & (kRingFrames - 1)) * kChannels;
            gRing[slot] = buffer[i * kChannels];
            gRing[slot + 1] = buffer[i * kChannels + 1];
        }
    } else if (inOperationID == kAudioServerPlugInIOOperationReadInput && inStreamObjectID == kObjectID_StreamInput) {
        UInt64 at = (UInt64)inIOCycleInfo->mInputTime.mSampleTime;
        for (UInt32 i = 0; i < inIOBufferFrameSize; ++i) {
            UInt64 slot = ((at + i) & (kRingFrames - 1)) * kChannels;
            buffer[i * kChannels] = gRing[slot];
            buffer[i * kChannels + 1] = gRing[slot + 1];
            gRing[slot] = 0;
            gRing[slot + 1] = 0;
        }
    }
    return 0;
}

static OSStatus SM_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                  UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                  const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    return 0;
}

// MARK: - Entry point

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    SM_QueryInterface,
    SM_AddRef,
    SM_Release,
    SM_Initialize,
    SM_CreateDevice,
    SM_DestroyDevice,
    SM_AddDeviceClient,
    SM_RemoveDeviceClient,
    SM_PerformDeviceConfigurationChange,
    SM_AbortDeviceConfigurationChange,
    SM_HasProperty,
    SM_IsPropertySettable,
    SM_GetPropertyDataSize,
    SM_GetPropertyData,
    SM_SetPropertyData,
    SM_StartIO,
    SM_StopIO,
    SM_GetZeroTimeStamp,
    SM_WillDoIOOperation,
    SM_BeginIOOperation,
    SM_DoIOOperation,
    SM_EndIOOperation,
};

// Named in Info.plist as the factory for the audio server plug-in type.
void* SubmixMic_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    if (!CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriverRef;
}
