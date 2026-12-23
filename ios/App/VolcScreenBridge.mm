#import "VoiceBridge.h"
#import <QuartzCore/QuartzCore.h>

#if __has_include(<VolcEngineRTC/native/bytertc_engine_ex.h>)
#include <VolcEngineRTC/native/bytertc_engine_ex.h>
#elif __has_include(<VolcEngineRTC/Core/bytertc_engine_ex.h>)
#include <VolcEngineRTC/Core/bytertc_engine_ex.h>
#elif __has_include(<VolcEngineRTC/bytertc_engine_ex.h>)
#include <VolcEngineRTC/bytertc_engine_ex.h>
#else
#error "VolcEngineRTC C++ header bytertc_engine_ex.h not found"
#endif

static inline bytertc::IRTCEngineEx * _Nullable VDGetNativeEngineEx(ByteRTCEngine * _Nullable engine) {
    if (!engine) {
        return nullptr;
    }
    void *raw = [engine getNativeHandle];
    return static_cast<bytertc::IRTCEngineEx *>(raw);
}

int VDVolcExConfigureScreenExternal(ByteRTCEngine * _Nonnull engine, int * _Nullable outAudioRC) {
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        if (outAudioRC) *outAudioRC = -201;
        return -201;
    }

    bytertc::VideoSourceConfig srcCfg;
    srcCfg.source_type = bytertc::kVideoSourceTypeExternal;
    srcCfg.content_category = bytertc::kVideoContentCategoryScreen;
    int videoRC = ex->setVideoSource(bytertc::kStreamIndexScreen, srcCfg);

    bytertc::AudioContentTypeConfig audioCfg;
    audioCfg.has_mic = false;
    audioCfg.has_screen_audio = true;
    audioCfg.has_media_player = false;
    int audioRC = ex->setAudioContentType(bytertc::kStreamIndexScreen, audioCfg);
    if (outAudioRC) {
        *outAudioRC = audioRC;
    }

    return videoRC;
}

int VDVolcExSetScreenEncoderConfig(ByteRTCEngine * _Nonnull engine,
                                   int width,
                                   int height,
                                   int frameRate,
                                   int maxBitrateKbps) {
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        return -201;
    }
    if (width < 2 || height < 2 || frameRate <= 0) {
        return -2;
    }

    bytertc::VideoEncoderConfig cfg;
    cfg.width = width;
    cfg.height = height;
    cfg.frame_rate = frameRate;
    cfg.max_bitrate = maxBitrateKbps;
    cfg.min_bitrate = 0;
    cfg.key_frame_interval_ms = 0;
    cfg.encoder_preference = bytertc::VideoEncodePreference::kVideoEncodePreferenceFramerate;
    return ex->setVideoEncoderConfig(bytertc::kStreamIndexScreen, &cfg, 1);
}

int VDVolcExPushScreenVideoFrame(ByteRTCEngine * _Nonnull engine,
                                 CVPixelBufferRef _Nonnull pixelBuffer,
                                 CMTime timestamp,
                                 int rotationDegrees) {
    if (!engine || !pixelBuffer) {
        return -2;
    }
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        return -201;
    }

    const size_t w = CVPixelBufferGetWidth(pixelBuffer);
    const size_t h = CVPixelBufferGetHeight(pixelBuffer);
    if (w < 2 || h < 2) {
        return -2;
    }

    int64_t tsUs = 0;
    if (CMTIME_IS_NUMERIC(timestamp)) {
        const double sec = CMTimeGetSeconds(timestamp);
        if (sec > 0.0) {
            tsUs = static_cast<int64_t>(sec * 1000000.0);
        }
    }
    if (tsUs <= 0) {
        tsUs = static_cast<int64_t>(CACurrentMediaTime() * 1000000.0);
    }

    bytertc::VideoRotation rot = bytertc::kVideoRotation0;
    switch (rotationDegrees) {
        case 90:
            rot = bytertc::kVideoRotation90;
            break;
        case 180:
            rot = bytertc::kVideoRotation180;
            break;
        case 270:
            rot = bytertc::kVideoRotation270;
            break;
        default:
            rot = bytertc::kVideoRotation0;
            break;
    }

    bytertc::VideoFrameData frame;
    frame.buffer_type = bytertc::kVideoBufferTypeCVPixelBuffer;
    frame.pixel_format = bytertc::kVideoPixelFormatUnknown;
    frame.content_type = bytertc::kVideoContentTypeNormalFrame;
    frame.width = static_cast<int>(w);
    frame.height = static_cast<int>(h);
    frame.rotation = rot;
    frame.timestamp_us = tsUs;
    frame.hw_buffer = static_cast<void *>(pixelBuffer);

    return ex->pushExternalVideoFrame(bytertc::kStreamIndexScreen, frame);
}
