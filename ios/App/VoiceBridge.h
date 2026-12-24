#ifndef VD_VOICE_BRIDGE_H
#define VD_VOICE_BRIDGE_H
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

@class UIView;
@class VDVolcCppClient;

NS_ASSUME_NONNULL_BEGIN

@protocol VDVolcCppClientDelegate <NSObject>
@optional
- (void)volcClient:(VDVolcCppClient *)client
    onRoomStateChanged:(NSString *)roomID
                   uid:(NSString *)uid
                 state:(NSInteger)state;
- (void)volcClient:(VDVolcCppClient *)client
    onUserPublishStreamVideo:(NSString *)streamID
                      userId:(NSString *)userId
                    isScreen:(BOOL)isScreen
                   isPublish:(BOOL)isPublish;
- (void)volcClient:(VDVolcCppClient *)client
    onUserPublishStreamAudio:(NSString *)streamID
                      userId:(NSString *)userId
                    isScreen:(BOOL)isScreen
                   isPublish:(BOOL)isPublish;
- (void)volcClient:(VDVolcCppClient *)client
    onUserVisibilityChanged:(BOOL)visible
                  errorCode:(NSInteger)errorCode;
- (void)volcClient:(VDVolcCppClient *)client
    onStreamPublishSuccess:(NSString *)userId
                  isScreen:(BOOL)isScreen;
- (void)volcClient:(VDVolcCppClient *)client
    onLocalScreenStatsWidth:(NSInteger)encW
                     height:(NSInteger)encH
                      inFPS:(NSInteger)inFPS
                     encFPS:(NSInteger)encFPS
                    encKbps:(NSInteger)encKbps
                    sentFPS:(NSInteger)sentFPS
                   sentKbps:(NSInteger)sentKbps;
- (void)volcClient:(VDVolcCppClient *)client
    onVideoPublishStateChanged:(NSString *)streamID
                      isScreen:(BOOL)isScreen
                         state:(NSInteger)state
                        reason:(NSInteger)reason;
- (void)volcClient:(VDVolcCppClient *)client
    onAudioPublishStateChanged:(NSString *)streamID
                      isScreen:(BOOL)isScreen
                         state:(NSInteger)state
                        reason:(NSInteger)reason;
- (void)volcClient:(VDVolcCppClient *)client
    onVideoSubscribeStateChanged:(NSString *)streamID
                           state:(NSInteger)state
                          reason:(NSInteger)reason;
- (void)volcClient:(VDVolcCppClient *)client
    onAudioSubscribeStateChanged:(NSString *)streamID
                           state:(NSInteger)state
                          reason:(NSInteger)reason;
- (void)volcClient:(VDVolcCppClient *)client
       onUserLeave:(NSString *)uid
            reason:(NSInteger)reason;
- (void)volcClient:(VDVolcCppClient *)client
    onFirstRemoteVideoFrameRendered:(NSString *)streamID;
- (void)volcClient:(VDVolcCppClient *)client
    onVideoFrameSendStateChanged:(NSString *)streamID
                        isScreen:(BOOL)isScreen
                           state:(NSInteger)state;
- (void)volcClient:(VDVolcCppClient *)client
    onRemoteVideoStateChanged:(NSString *)streamID
                        state:(NSInteger)state
                       reason:(NSInteger)reason;
- (void)volcClient:(VDVolcCppClient *)client
    onLocalAudioLevelDB:(NSInteger)clampedDB
           linearVolume:(NSInteger)linearVolume
                    vad:(BOOL)vad;
- (void)volcClient:(VDVolcCppClient *)client
    onRemoteSpeakingUsers:(NSArray<NSString *> *)userIDs;
@end

/// Pure C++ VolcEngineRTC session owner wrapping IRTCEngineEx::createRTCEngineExMulti
/// and IRTCRoomEx directly, bypassing the broken iOS ObjC ByteRTCEngineEx/ByteRTCRoomEx
/// wrapper that stalls kStreamIndexScreen video delivery on VolcEngineRTC 3.60.108.
@interface VDVolcCppClient : NSObject

+ (nullable instancetype)clientWithAppID:(NSString *)appID
                                  roomID:(NSString *)roomID
                                  userID:(NSString *)userID
                                   token:(NSString *)token
                                 visible:(BOOL)visible
                                delegate:(id<VDVolcCppClientDelegate>)delegate
                               outStatus:(nullable int32_t *)outStatus;

/// Fast, non-blocking detach on caller thread: stops all future delegate callbacks immediately.
- (void)detach;

/// Blocking teardown (call on dedicated lifecycle queue): unpublishes, leaves, destroys room & engine.
- (void)destroyBlocking;

- (int32_t)setUserVisibility:(BOOL)visible;
- (int32_t)updateToken:(NSString *)token;

- (int32_t)setAnsMode:(int32_t)ansMode;
- (int32_t)setCaptureVolume:(int32_t)volume;
- (int32_t)setPlaybackVolume:(int32_t)volume;
- (int32_t)setRemoteAudioPlaybackVolume:(NSString *)streamID volume:(int32_t)volume;
- (int32_t)enableAudioPropertiesReportWithIntervalMs:(int32_t)intervalMs
                                           enableVad:(BOOL)enableVad
                                              smooth:(float)smooth;

- (int32_t)startAudioCapture;
- (int32_t)stopAudioCapture;
- (int32_t)publishMainAudio:(BOOL)publish;

- (int32_t)subscribeStreamAudio:(NSString *)streamID subscribe:(BOOL)subscribe;
- (int32_t)subscribeStreamVideo:(NSString *)streamID subscribe:(BOOL)subscribe;
- (int32_t)setRemoteVideoCanvas:(NSString *)streamID
                           view:(nullable UIView *)view
                     fillScreen:(BOOL)fillScreen;

- (int32_t)configureScreenExternalWithContentCategory:(int32_t)contentCategory
                                         includeAudio:(BOOL)includeAudio
                                           outAudioRC:(nullable int32_t *)outAudioRC;
- (int32_t)setScreenEncoderWidth:(int32_t)width
                          height:(int32_t)height
                       frameRate:(int32_t)frameRate
                  maxBitrateKbps:(int32_t)maxBitrateKbps
              keyFrameIntervalMs:(int32_t)keyFrameIntervalMs;
- (int32_t)publishScreenVideo:(BOOL)includeVideo audio:(BOOL)includeAudio;
- (int32_t)unpublishScreenVideo:(BOOL)includeVideo audio:(BOOL)includeAudio;

- (int32_t)pushScreenPixelBuffer:(CVPixelBufferRef)pixelBuffer
                 rotationDegrees:(int32_t)rotationDegrees
                     outNonBlack:(nullable int32_t *)outNonBlack;
- (int32_t)pushScreenColorBarWidth:(int32_t)width
                            height:(int32_t)height
                        frameIndex:(int32_t)frameIndex;
- (int32_t)pushScreenAudioPCM:(NSData *)pcmData;

- (void)resetScreenVideoState;
- (void)resetLocalEncodedStats;
- (void)getLocalEncodedFrames:(nullable uint64_t *)outFrames
                    keyframes:(nullable uint64_t *)outKeyframes
                    codecType:(nullable int32_t *)outCodecType
                 lastKeyBytes:(nullable int32_t *)outLastKeyBytes
                   keyHeadHex:(nullable char *)outKeyHeadHex
                     capacity:(int32_t)keyHeadHexCap;

@end

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
extern "C" {
#endif

extern char * _Nullable VDVoiceCall(const char * _Nonnull request);
extern void VDVoiceFree(char * _Nonnull response);

#ifdef __cplusplus
}
#endif
#endif
