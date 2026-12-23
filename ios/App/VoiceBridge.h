#pragma once
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VolcEngineRTC/VolcEngineRTC.h>

@interface ByteRTCEngine (VDScreenShareBridge)
- (int)setScreenVideoEncoderConfig:(ByteRTCVideoEncoderConfig * _Nullable)config;
- (int)pushScreenVideoFrame:(CVPixelBufferRef _Nonnull)frame time:(CMTime)time rotation:(int)rotation;
@end

extern char * _Nullable VDVoiceCall(const char * _Nonnull request);
extern void VDVoiceFree(char * _Nonnull response);
