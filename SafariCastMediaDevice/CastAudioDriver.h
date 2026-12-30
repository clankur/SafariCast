#ifndef CAST_AUDIO_DRIVER_H
#define CAST_AUDIO_DRIVER_H

#if __has_include(<CoreAudio/AudioServerPlugIn.h>)
#include <CoreAudio/AudioServerPlugIn.h>
#else
#include <MacTypes.h>
#endif
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Callback invoked when the system starts or stops CoreAudio IO on the virtual Cast speaker.
typedef void (*CastAudioDriverIOStateCallback)(bool isRunning, void * _Nullable context);

/// Callback invoked if CoreAudio interrupts the MediaDeviceExtension driver registration.
typedef void (*CastAudioDriverInterruptionCallback)(void * _Nullable context);

/// Callback invoked for non-realtime diagnostic logging (registration, properties, StartIO/StopIO).
typedef void (*CastAudioDriverLogCallback)(const char * _Nonnull message, void * _Nullable context);

/// Configures and registers the single-device remote streaming AudioServerPlugIn with iOS 27 CoreAudio.
/// `deviceUID` MUST match `MediaOutputDevice.id.uuidString`.
OSStatus CastAudioDriverRegister(
    const char * _Nonnull deviceUID,
    const char * _Nonnull deviceName,
    CastAudioDriverIOStateCallback _Nullable ioStateCallback,
    CastAudioDriverInterruptionCallback _Nullable interruptionCallback,
    CastAudioDriverLogCallback _Nullable logCallback,
    void * _Nullable callbackContext
);

/// Unregisters the AudioServerPlugIn from iOS 27 CoreAudio and clears buffered samples.
OSStatus CastAudioDriverUnregister(void);

/// Reads up to `maxFloatSamples` interleaved stereo 48 kHz Float32 samples from the lock-free ring buffer.
/// Returns the exact number of floats written to `outBuffer` (always a multiple of 2, stereo pairs).
uint32_t CastAudioDriverReadFloatSamples(float * _Nonnull outBuffer, uint32_t maxFloatSamples);

/// Discards any queued audio samples in the ring buffer (safe to call from the consumer thread).
void CastAudioDriverResetRingBuffer(void);

/// Returns true while CoreAudio has active IO running on the virtual Cast device.
bool CastAudioDriverIsIORunning(void);

#ifdef __cplusplus
}
#endif

#endif // CAST_AUDIO_DRIVER_H
