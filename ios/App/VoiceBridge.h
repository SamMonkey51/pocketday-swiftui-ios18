#ifndef VD_VOICE_BRIDGE_H
#define VD_VOICE_BRIDGE_H
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VolcEngineRTC/VolcEngineRTC.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Configures kStreamIndexScreen on a real ByteRTCEngineEx (created via createRTCEngineExMulti)
/// to accept external CVPixelBuffer screen video frames and external screen audio.
/// Returns the video-source status code and optionally writes the audio-content status code to outAudioRC.
int VDVolcExConfigureScreenExternal(ByteRTCEngine * _Nonnull engine, int * _Nullable outAudioRC);

/// Updates video encoder resolution, FPS, and max bitrate on kStreamIndexScreen via C++ IRTCEngineEx.
int VDVolcExSetScreenEncoderConfig(ByteRTCEngine * _Nonnull engine,
                                   int width,
                                   int height,
                                   int frameRate,
                                   int maxBitrateKbps);

/// Pushes an NV12 CVPixelBuffer frame to kStreamIndexScreen via C++ IRTCEngineEx::pushExternalVideoFrame.
int VDVolcExPushScreenVideoFrame(ByteRTCEngine * _Nonnull engine,
                                 CVPixelBufferRef _Nonnull pixelBuffer,
                                 CMTime timestamp,
                                 int rotationDegrees);

extern char * _Nullable VDVoiceCall(const char * _Nonnull request);
extern void VDVoiceFree(char * _Nonnull response);

#ifdef __cplusplus
}
#endif
#endif
