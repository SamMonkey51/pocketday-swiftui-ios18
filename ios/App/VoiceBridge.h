#ifndef VD_VOICE_BRIDGE_H
#define VD_VOICE_BRIDGE_H
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VolcEngineRTC/VolcEngineRTC.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Configures kStreamIndexScreen on a real ByteRTCEngineEx (created via createRTCEngineExMulti)
/// to accept external I420 raw-memory video frames and external screen audio.
/// contentCategory: 0 = kVideoContentCategoryCamera (VideoToolbox HW / full FPS), 1 = kVideoContentCategoryScreen.
/// Returns the video-source status code and optionally writes the audio-content status code to outAudioRC.
int VDVolcExConfigureScreenExternal(ByteRTCEngine * _Nonnull engine,
                                    int contentCategory,
                                    int * _Nullable outAudioRC);

/// Updates video encoder resolution, FPS, max bitrate, and periodic keyframe interval (ms, 0 = SDK default)
/// on kStreamIndexScreen via C++ IRTCEngineEx.
int VDVolcExSetScreenEncoderConfig(ByteRTCEngine * _Nonnull engine,
                                   int width,
                                   int height,
                                   int frameRate,
                                   int maxBitrateKbps,
                                   int keyFrameIntervalMs);

/// Registers or unregisters the C++ ILocalEncodedVideoFrameObserver on IRTCEngineEx to count actual
/// encoded frames and IDR keyframes produced by the local encoder (matching PC rtc_worker_main.cpp).
int VDVolcExSetLocalEncodedObserver(ByteRTCEngine * _Nonnull engine, int enable);

/// Reads atomic counters and the first 8 bytes (hex, NUL-terminated) of the latest I-frame
/// from the local encoded video frame observer.
void VDVolcExGetLocalEncodedStats(uint64_t * _Nullable outEncodedFrames,
                                  uint64_t * _Nullable outKeyframes,
                                  int * _Nullable outCodecType,
                                  int * _Nullable outLastKeyBytes,
                                  char * _Nullable outKeyHeadHex,
                                  int keyHeadHexCap);

/// Clears ByteRTCRoomConfig.streamId to nil so joinRoom forwards stream_id = nullptr
/// (matching native C++ RTCRoomConfig{} instead of ObjC's default empty string @"").
/// Returns YES if the getter confirms streamId is nil.
BOOL VDVolcClearRoomStreamID(ByteRTCRoomConfig * _Nonnull config);

/// Runs an isolated pure C++ IRTCEngineEx::createRTCEngineExMulti test mirroring Windows
/// volc_tx_probe.cpp mode 0 verbatim (1920x1080@15fps 3500kbps I420 color bars on kStreamIndexScreen).
/// Must be called on a background thread while no other engine holds the same room/uid.
NSString * _Nonnull VDVolcExRunPureCppMode0Test(NSString * _Nonnull appID,
                                                NSString * _Nonnull roomID,
                                                NSString * _Nonnull userID,
                                                NSString * _Nonnull token,
                                                int durationSeconds);

/// Runs 4 sequential 7-second ObjC ByteRTCEngineEx/ByteRTCRoomEx bisect sessions with distinct
/// 16:9 resolutions (B:1280x720 minimal nil streamId, C:1360x768 default empty streamId,
/// D:1440x810 + enableAudioPropertiesReport, E:1600x900 + setAnsMode/setCaptureVolume).
/// Must be called on a background thread while no other engine holds the same room/uid.
NSString * _Nonnull VDVolcExRunObjCBisectTest(NSString * _Nonnull appID,
                                              NSString * _Nonnull roomID,
                                              NSString * _Nonnull userID,
                                              NSString * _Nonnull token);

/// Converts a CVPixelBuffer (NV12 / I420 / BGRA) to planar I420 and pushes it via
/// kVideoBufferTypeRawMemory to kStreamIndexScreen (matching the working desktop pipeline).
/// If outNonBlack is non-null, writes 1 when the 3x3 luma grid has visible non-black pixels, else 0.
int VDVolcExPushScreenVideoFrame(ByteRTCEngine * _Nonnull engine,
                                 CVPixelBufferRef _Nonnull pixelBuffer,
                                 CMTime timestamp,
                                 int rotationDegrees,
                                 int * _Nullable outNonBlack);

/// Generates an animated SMPTE-style I420 color-bar diagnostic frame and pushes it to kStreamIndexScreen.
int VDVolcExPushTestColorBarFrame(ByteRTCEngine * _Nonnull engine,
                                  int width,
                                  int height,
                                  int frameIndex);

/// Re-pushes the most recently converted I420 screen frame with a fresh monotonic timestamp
/// (e.g. right after onStreamPublishSuccess confirms the screen track is live).
int VDVolcExResendLastScreenVideoFrame(ByteRTCEngine * _Nonnull engine);

/// Clears the cached I420 screen frame buffer when local screen sharing stops or disconnects.
void VDVolcExResetScreenVideoState(void);

extern char * _Nullable VDVoiceCall(const char * _Nonnull request);
extern void VDVoiceFree(char * _Nonnull response);

#ifdef __cplusplus
}
#endif
#endif
