#import "VoiceBridge.h"
#import <QuartzCore/QuartzCore.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#if __has_include(<VolcEngineRTC/native/bytertc_engine_ex.h>)
#include <VolcEngineRTC/native/bytertc_engine_ex.h>
#include <VolcEngineRTC/native/bytertc_room_ex.h>
#elif __has_include(<VolcEngineRTC/Core/bytertc_engine_ex.h>)
#include <VolcEngineRTC/Core/bytertc_engine_ex.h>
#include <VolcEngineRTC/Core/bytertc_room_ex.h>
#elif __has_include(<VolcEngineRTC/bytertc_engine_ex.h>)
#include <VolcEngineRTC/bytertc_engine_ex.h>
#include <VolcEngineRTC/bytertc_room_ex.h>
#else
#error "VolcEngineRTC C++ header bytertc_engine_ex.h not found"
#endif

static_assert(sizeof(bytertc::VideoFrameData) == 200, "VideoFrameData ABI size mismatch");
static_assert(alignof(bytertc::VideoFrameData) == 8, "VideoFrameData ABI align mismatch");
static_assert(offsetof(bytertc::VideoFrameData, plane_data) == 16, "VideoFrameData plane_data offset mismatch");
static_assert(offsetof(bytertc::VideoFrameData, timestamp_us) == 104, "VideoFrameData timestamp_us offset mismatch");
static_assert(static_cast<int>(bytertc::kStreamIndexScreen) == 1, "kStreamIndexScreen enum mismatch");
static_assert(static_cast<int>(bytertc::kMediaStreamTypeVideo) == 2, "kMediaStreamTypeVideo enum mismatch");

namespace {

struct CachedI420Frame {
    std::mutex mu;
    std::vector<uint8_t> data;
    int width = 0;
    int height = 0;
    bytertc::VideoRotation rotation = bytertc::kVideoRotation0;
    int64_t lastTsUs = 0;
};

CachedI420Frame &ScreenFrameCache() {
    static CachedI420Frame *cache = new CachedI420Frame();
    return *cache;
}

class LocalEncodedObserver final : public bytertc::ILocalEncodedVideoFrameObserver {
public:
    std::atomic<uint64_t> encodedFrames{0};
    std::atomic<uint64_t> keyframes{0};
    std::atomic<int> lastCodecType{0};
    std::atomic<int> lastKeyBytes{0};
    std::mutex headMu;
    char lastKeyHeadHex[17] = {0};

    void reset() {
        encodedFrames.store(0, std::memory_order_relaxed);
        keyframes.store(0, std::memory_order_relaxed);
        lastCodecType.store(0, std::memory_order_relaxed);
        lastKeyBytes.store(0, std::memory_order_relaxed);
        std::lock_guard<std::mutex> lk(headMu);
        lastKeyHeadHex[0] = '\0';
    }

    void onLocalEncodedVideoFrame(bytertc::IVideoSource *, const bytertc::IEncodedVideoFrame &frame) override {
        encodedFrames.fetch_add(1, std::memory_order_relaxed);
        lastCodecType.store(static_cast<int>(frame.codecType()), std::memory_order_relaxed);
        if (frame.pictureType() == bytertc::kVideoPictureTypeI) {
            keyframes.fetch_add(1, std::memory_order_relaxed);
            const int sz = frame.dataSize();
            lastKeyBytes.store(sz, std::memory_order_relaxed);
            const uint8_t *d = frame.data();
            if (d && sz > 0) {
                char hex[17] = {0};
                const int n = std::min(sz, 8);
                for (int i = 0; i < n; ++i) {
                    std::snprintf(hex + i * 2, 3, "%02x", d[i]);
                }
                std::lock_guard<std::mutex> lk(headMu);
                std::memcpy(lastKeyHeadHex, hex, sizeof(lastKeyHeadHex));
            }
        }
    }
};

LocalEncodedObserver &ScreenEncodedObserver() {
    static LocalEncodedObserver *obs = new LocalEncodedObserver();
    return *obs;
}

inline int64_t NextMonotonicSteadyUs(int64_t &lastTsUs) {
    int64_t nowUs = std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    if (nowUs <= lastTsUs) {
        nowUs = lastTsUs + 1;
    }
    lastTsUs = nowUs;
    return nowUs;
}

inline bytertc::VideoRotation ToVolcRotation(int rotationDegrees) {
    switch (rotationDegrees) {
        case 90:  return bytertc::kVideoRotation90;
        case 180: return bytertc::kVideoRotation180;
        case 270: return bytertc::kVideoRotation270;
        default:  return bytertc::kVideoRotation0;
    }
}

inline uint8_t ClampByte(int v) {
    return static_cast<uint8_t>(v < 0 ? 0 : (v > 255 ? 255 : v));
}

bool ConvertPixelBufferToI420(CVPixelBufferRef pixelBuffer,
                              std::vector<uint8_t> &outBuf,
                              int &outWidth,
                              int &outHeight) {
    const size_t rawW = CVPixelBufferGetWidth(pixelBuffer);
    const size_t rawH = CVPixelBufferGetHeight(pixelBuffer);
    const int w = static_cast<int>(rawW & ~size_t(1));
    const int h = static_cast<int>(rawH & ~size_t(1));
    if (w < 2 || h < 2 || w > 16384 || h > 16384) {
        return false;
    }

    const size_t yArea = static_cast<size_t>(w) * static_cast<size_t>(h);
    const int halfW = w / 2;
    const int halfH = h / 2;
    const size_t uvArea = static_cast<size_t>(halfW) * static_cast<size_t>(halfH);
    const size_t totalBytes = yArea + uvArea * 2;

    if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return false;
    }

    bool ok = false;
    const OSType fmt = CVPixelBufferGetPixelFormatType(pixelBuffer);
    outBuf.resize(totalBytes);
    uint8_t *yDst = outBuf.data();
    uint8_t *uDst = yDst + yArea;
    uint8_t *vDst = uDst + uvArea;

    if (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
        if (CVPixelBufferGetPlaneCount(pixelBuffer) >= 2) {
            const uint8_t *ySrc = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0));
            const uint8_t *uvSrc = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1));
            const size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
            const size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
            if (ySrc && uvSrc && yStride >= static_cast<size_t>(w) && uvStride >= static_cast<size_t>(w)) {
                if (yStride == static_cast<size_t>(w)) {
                    std::memcpy(yDst, ySrc, yArea);
                } else {
                    for (int row = 0; row < h; ++row) {
                        std::memcpy(yDst + static_cast<size_t>(row) * w,
                                    ySrc + static_cast<size_t>(row) * yStride,
                                    static_cast<size_t>(w));
                    }
                }
                for (int row = 0; row < halfH; ++row) {
                    const uint8_t *srcRow = uvSrc + static_cast<size_t>(row) * uvStride;
                    uint8_t *uRow = uDst + static_cast<size_t>(row) * halfW;
                    uint8_t *vRow = vDst + static_cast<size_t>(row) * halfW;
                    for (int col = 0; col < halfW; ++col) {
                        uRow[col] = srcRow[col * 2];
                        vRow[col] = srcRow[col * 2 + 1];
                    }
                }
                ok = true;
            }
        }
    } else if (fmt == kCVPixelFormatType_420YpCbCr8Planar ||
               fmt == kCVPixelFormatType_420YpCbCr8PlanarFullRange) {
        if (CVPixelBufferGetPlaneCount(pixelBuffer) >= 3) {
            const uint8_t *planes[3] = {
                static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)),
                static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)),
                static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 2)),
            };
            const size_t strides[3] = {
                CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0),
                CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1),
                CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 2),
            };
            uint8_t *dsts[3] = { yDst, uDst, vDst };
            const int widths[3] = { w, halfW, halfW };
            const int heights[3] = { h, halfH, halfH };
            if (planes[0] && planes[1] && planes[2] &&
                strides[0] >= static_cast<size_t>(widths[0]) &&
                strides[1] >= static_cast<size_t>(widths[1]) &&
                strides[2] >= static_cast<size_t>(widths[2])) {
                for (int p = 0; p < 3; ++p) {
                    if (strides[p] == static_cast<size_t>(widths[p])) {
                        std::memcpy(dsts[p], planes[p], static_cast<size_t>(widths[p]) * heights[p]);
                    } else {
                        for (int row = 0; row < heights[p]; ++row) {
                            std::memcpy(dsts[p] + static_cast<size_t>(row) * widths[p],
                                        planes[p] + static_cast<size_t>(row) * strides[p],
                                        static_cast<size_t>(widths[p]));
                        }
                    }
                }
                ok = true;
            }
        }
    } else if (fmt == kCVPixelFormatType_32BGRA) {
        const uint8_t *bgra = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(pixelBuffer));
        const size_t stride = CVPixelBufferGetBytesPerRow(pixelBuffer);
        if (bgra && stride >= static_cast<size_t>(w) * 4) {
            for (int row = 0; row < h; ++row) {
                const uint8_t *srcRow = bgra + static_cast<size_t>(row) * stride;
                uint8_t *yRow = yDst + static_cast<size_t>(row) * w;
                for (int col = 0; col < w; ++col) {
                    const int b = srcRow[col * 4];
                    const int g = srcRow[col * 4 + 1];
                    const int r = srcRow[col * 4 + 2];
                    yRow[col] = ClampByte(((66 * r + 129 * g + 25 * b + 128) >> 8) + 16);
                }
            }
            for (int row = 0; row < halfH; ++row) {
                const uint8_t *srcRow0 = bgra + static_cast<size_t>(row * 2) * stride;
                const uint8_t *srcRow1 = bgra + static_cast<size_t>(row * 2 + 1) * stride;
                uint8_t *uRow = uDst + static_cast<size_t>(row) * halfW;
                uint8_t *vRow = vDst + static_cast<size_t>(row) * halfW;
                for (int col = 0; col < halfW; ++col) {
                    const int x0 = col * 8;
                    const int x1 = x0 + 4;
                    const int b = (srcRow0[x0] + srcRow0[x1] + srcRow1[x0] + srcRow1[x1]) >> 2;
                    const int g = (srcRow0[x0 + 1] + srcRow0[x1 + 1] + srcRow1[x0 + 1] + srcRow1[x1 + 1]) >> 2;
                    const int r = (srcRow0[x0 + 2] + srcRow0[x1 + 2] + srcRow1[x0 + 2] + srcRow1[x1 + 2]) >> 2;
                    uRow[col] = ClampByte(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);
                    vRow[col] = ClampByte(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
                }
            }
            ok = true;
        }
    }

    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    if (!ok) {
        return false;
    }
    outWidth = w;
    outHeight = h;
    return true;
}

bool SampleI420NonBlack(const std::vector<uint8_t> &buf, int w, int h) {
    if (w < 4 || h < 4 || buf.size() < static_cast<size_t>(w) * static_cast<size_t>(h)) {
        return false;
    }
    for (int row = 1; row <= 3; ++row) {
        for (int col = 1; col <= 3; ++col) {
            if (buf[static_cast<size_t>(h * row / 4) * static_cast<size_t>(w) + static_cast<size_t>(w * col / 4)] > 25) {
                return true;
            }
        }
    }
    return false;
}

int PushCachedI420Locked(bytertc::IRTCEngineEx *ex, CachedI420Frame &cache) {
    if (!ex || cache.width < 2 || cache.height < 2) {
        return -2;
    }
    const size_t yArea = static_cast<size_t>(cache.width) * static_cast<size_t>(cache.height);
    const int halfW = cache.width / 2;
    const size_t uvArea = static_cast<size_t>(halfW) * static_cast<size_t>(cache.height / 2);
    if (cache.data.size() < yArea + uvArea * 2) {
        return -2;
    }

    // Match the working PC desktop ScreenForwarder (rtc_worker_main.cpp) bit-for-bit:
    // kVideoBufferTypeRawMemory + kVideoPixelFormatI420 + 3 contiguous planes + steady_clock us.
    bytertc::VideoFrameData frame{};
    frame.buffer_type = bytertc::kVideoBufferTypeRawMemory;
    frame.pixel_format = bytertc::kVideoPixelFormatI420;
    frame.content_type = bytertc::kVideoContentTypeNormalFrame;
    frame.number_of_planes = 3;
    frame.plane_data[0] = cache.data.data();
    frame.plane_data[1] = frame.plane_data[0] + yArea;
    frame.plane_data[2] = frame.plane_data[1] + uvArea;
    frame.plane_stride[0] = cache.width;
    frame.plane_stride[1] = halfW;
    frame.plane_stride[2] = halfW;
    frame.width = cache.width;
    frame.height = cache.height;
    frame.rotation = cache.rotation;
    frame.timestamp_us = NextMonotonicSteadyUs(cache.lastTsUs);
    return ex->pushExternalVideoFrame(bytertc::kStreamIndexScreen, frame);
}

}  // namespace

static inline bytertc::IRTCEngineEx * _Nullable VDGetNativeEngineEx(ByteRTCEngine * _Nullable engine) {
    if (!engine) {
        return nullptr;
    }
    void *raw = [engine getNativeHandle];
    return static_cast<bytertc::IRTCEngineEx *>(raw);
}

int VDVolcExConfigureScreenExternal(ByteRTCEngine * _Nonnull engine,
                                    int contentCategory,
                                    int * _Nullable outAudioRC) {
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        if (outAudioRC) *outAudioRC = -201;
        return -201;
    }

    bytertc::VideoSourceConfig srcCfg;
    srcCfg.source_type = bytertc::kVideoSourceTypeExternal;
    srcCfg.content_category = (contentCategory == 0)
        ? bytertc::kVideoContentCategoryCamera
        : bytertc::kVideoContentCategoryScreen;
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
                                   int maxBitrateKbps,
                                   int keyFrameIntervalMs) {
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        return -201;
    }
    const int evenW = width & ~1;
    const int evenH = height & ~1;
    if (evenW < 2 || evenH < 2 || frameRate <= 0) {
        return -2;
    }

    bytertc::VideoEncoderConfig cfg;
    cfg.width = evenW;
    cfg.height = evenH;
    cfg.frame_rate = frameRate;
    cfg.max_bitrate = maxBitrateKbps;
    cfg.min_bitrate = 0;
    cfg.key_frame_interval_ms = keyFrameIntervalMs > 0 ? keyFrameIntervalMs : 0;
    cfg.encoder_preference = bytertc::VideoEncodePreference::kVideoEncodePreferenceFramerate;
    return ex->setVideoEncoderConfig(bytertc::kStreamIndexScreen, &cfg, 1);
}

int VDVolcExSetLocalEncodedObserver(ByteRTCEngine * _Nonnull engine, int enable) {
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        return -201;
    }
    LocalEncodedObserver &obs = ScreenEncodedObserver();
    if (enable) {
        obs.reset();
        return ex->registerLocalEncodedVideoFrameObserver(&obs);
    }
    int rc = ex->registerLocalEncodedVideoFrameObserver(nullptr);
    obs.reset();
    return rc;
}

void VDVolcExGetLocalEncodedStats(uint64_t * _Nullable outEncodedFrames,
                                  uint64_t * _Nullable outKeyframes,
                                  int * _Nullable outCodecType,
                                  int * _Nullable outLastKeyBytes,
                                  char * _Nullable outKeyHeadHex,
                                  int keyHeadHexCap) {
    LocalEncodedObserver &obs = ScreenEncodedObserver();
    if (outEncodedFrames) *outEncodedFrames = obs.encodedFrames.load(std::memory_order_relaxed);
    if (outKeyframes) *outKeyframes = obs.keyframes.load(std::memory_order_relaxed);
    if (outCodecType) *outCodecType = obs.lastCodecType.load(std::memory_order_relaxed);
    if (outLastKeyBytes) *outLastKeyBytes = obs.lastKeyBytes.load(std::memory_order_relaxed);
    if (outKeyHeadHex && keyHeadHexCap > 0) {
        std::lock_guard<std::mutex> lk(obs.headMu);
        std::snprintf(outKeyHeadHex, static_cast<size_t>(keyHeadHexCap), "%s", obs.lastKeyHeadHex);
    }
}

namespace {

class PureCppEngEvents final : public bytertc::IRTCEngineEventHandler, public bytertc::ILocalEncodedVideoFrameObserver {
public:
    std::atomic<int> sendState{-1};
    std::atomic<int> encFrames{0};
    std::atomic<int> keyFrames{0};
    std::atomic<int> codecType{0};
    std::atomic<int> lastKeyBytes{0};
    std::mutex headMu;
    char keyHead[17] = {0};

    void onVideoFrameSendStateChanged(const char *, const bytertc::StreamInfo &info,
                                      const bytertc::RtcUser &, bytertc::FirstFrameSendState st) override {
        if (info.is_screen || info.stream_index == static_cast<int>(bytertc::kStreamIndexScreen)) {
            sendState.store(static_cast<int>(st), std::memory_order_relaxed);
        }
    }

    void onLocalEncodedVideoFrame(bytertc::IVideoSource *, const bytertc::IEncodedVideoFrame &frame) override {
        encFrames.fetch_add(1, std::memory_order_relaxed);
        codecType.store(static_cast<int>(frame.codecType()), std::memory_order_relaxed);
        if (frame.pictureType() == bytertc::kVideoPictureTypeI) {
            keyFrames.fetch_add(1, std::memory_order_relaxed);
            lastKeyBytes.store(frame.dataSize(), std::memory_order_relaxed);
            const uint8_t *d = frame.data();
            const int n = std::min(frame.dataSize(), 8);
            if (d && n > 0) {
                char hex[17] = {0};
                for (int i = 0; i < n; ++i) std::snprintf(hex + i * 2, 3, "%02x", d[i]);
                std::lock_guard<std::mutex> lk(headMu);
                std::memcpy(keyHead, hex, sizeof(keyHead));
            }
        }
    }
};

class PureCppRoomEvents final : public bytertc::IRTCRoomEventHandler {
public:
    std::atomic<bool> joined{false};
    std::atomic<int> roomState{-999};
    std::atomic<int> pubOk{0};
    std::atomic<int> encW{0}, encH{0}, encFPS{0}, sentFPS{0}, sentKbps{0};

    void onRoomStateChanged(const char *, const char *, int state, const char *) override {
        roomState.store(state, std::memory_order_relaxed);
        if (state == 0) joined.store(true, std::memory_order_release);
    }
    void onStreamPublishSuccess(const char *, bool is_screen) override {
        if (is_screen) pubOk.store(1, std::memory_order_relaxed);
    }
    void onLocalStreamStats(const char *, const bytertc::StreamInfo &info, const bytertc::LocalStreamStats &st) override {
        if (!info.is_screen && info.stream_index != static_cast<int>(bytertc::kStreamIndexScreen)) return;
        encW.store(st.video_stats.encoded_frame_width, std::memory_order_relaxed);
        encH.store(st.video_stats.encoded_frame_height, std::memory_order_relaxed);
        encFPS.store(st.video_stats.encoder_output_frame_rate, std::memory_order_relaxed);
        sentFPS.store(st.video_stats.sent_frame_rate, std::memory_order_relaxed);
        sentKbps.store(static_cast<int>(st.video_stats.sent_kbitrate), std::memory_order_relaxed);
    }
};

}  // namespace

NSString * _Nonnull VDVolcExRunPureCppMode0Test(NSString * _Nonnull appID,
                                                NSString * _Nonnull roomID,
                                                NSString * _Nonnull userID,
                                                NSString * _Nonnull token,
                                                int durationSeconds) {
    const std::string sApp = appID.UTF8String ?: "";
    const std::string sRoom = roomID.UTF8String ?: "";
    const std::string sUser = userID.UTF8String ?: "";
    const std::string sTok = token.UTF8String ?: "";
    const int secs = std::max(5, std::min(durationSeconds, 25));

    PureCppEngEvents engEv;
    PureCppRoomEvents roomEv;

    bytertc::EngineConfig cfg{};
    cfg.app_id = sApp.c_str();
    bytertc::IRTCEngineEx *ex = bytertc::IRTCEngineEx::createRTCEngineExMulti(cfg, &engEv);
    if (!ex) return @"C++直推失败: createRTCEngineExMulti=null";

    ex->registerLocalEncodedVideoFrameObserver(&engEv);
    bytertc::IRTCRoomEx *room = ex->createRTCRoomEx(sRoom.c_str());
    if (!room) {
        ex->registerLocalEncodedVideoFrameObserver(nullptr);
        bytertc::IRTCEngineEx::destroyRTCEngineExMulti(ex);
        return @"C++直推失败: createRTCRoomEx=null";
    }
    room->setRTCRoomEventHandler(&roomEv);

    bytertc::UserInfo ui{};
    ui.uid = sUser.c_str();
    bytertc::RTCRoomConfig rc{};
    rc.is_auto_publish_audio = false;
    rc.is_auto_publish_video = false;
    rc.is_auto_subscribe_audio = false;
    rc.is_auto_subscribe_video = false;
    int jrc = room->joinRoom(sTok.c_str(), ui, true, rc);
    for (int i = 0; i < 60 && !roomEv.joined.load(std::memory_order_acquire); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }

    bytertc::VideoSourceConfig srcCfg{};
    srcCfg.source_type = bytertc::kVideoSourceTypeExternal;
    srcCfg.content_category = bytertc::kVideoContentCategoryScreen;
    int srcRC = ex->setVideoSource(bytertc::kStreamIndexScreen, srcCfg);

    bytertc::AudioContentTypeConfig audCfg{};
    audCfg.has_mic = false;
    audCfg.has_screen_audio = true;
    audCfg.has_media_player = false;
    int audRC = ex->setAudioContentType(bytertc::kStreamIndexScreen, audCfg);

    bytertc::VideoEncoderConfig enc{};
    enc.width = 1920;
    enc.height = 1080;
    enc.frame_rate = 15;
    enc.max_bitrate = 3500;
    enc.min_bitrate = 0;
    enc.key_frame_interval_ms = 0;
    enc.encoder_preference = bytertc::kVideoEncodePreferenceFramerate;
    int encRC = ex->setVideoEncoderConfig(bytertc::kStreamIndexScreen, &enc, 1);

    int pubRC = room->publishStream(bytertc::kStreamIndexScreen, bytertc::kMediaStreamTypeVideo);

    const int w = 1920, h = 1080;
    const size_t yArea = static_cast<size_t>(w) * h;
    const size_t uvArea = static_cast<size_t>(w / 2) * (h / 2);
    std::vector<uint8_t> buf(yArea + uvArea * 2);
    static const uint8_t kBarY[8] = { 235, 210, 170, 145, 106,  81,  41,  64 };
    static const uint8_t kBarU[8] = { 128,  16, 166,  54, 202,  90, 240, 128 };
    static const uint8_t kBarV[8] = { 128, 146,  16,  34, 222, 240, 110, 128 };

    int pushed = 0;
    int64_t lastTs = 0;
    auto endAt = std::chrono::steady_clock::now() + std::chrono::seconds(secs);
    for (int f = 0; std::chrono::steady_clock::now() < endAt; ++f) {
        uint8_t *yDst = buf.data();
        uint8_t *uDst = yDst + yArea;
        uint8_t *vDst = uDst + uvArea;
        const int bandY = (f * 12) % h;
        for (int r = 0; r < h; ++r) {
            uint8_t *row = yDst + static_cast<size_t>(r) * w;
            if (r >= bandY && r < bandY + 68) std::memset(row, 235, w);
            else for (int c = 0; c < w; ++c) row[c] = kBarY[(c * 8) / w];
        }
        for (int r = 0; r < h / 2; ++r) {
            uint8_t *uRow = uDst + static_cast<size_t>(r) * (w / 2);
            uint8_t *vRow = vDst + static_cast<size_t>(r) * (w / 2);
            if (r * 2 >= bandY && r * 2 < bandY + 68) {
                std::memset(uRow, 128, w / 2);
                std::memset(vRow, 128, w / 2);
            } else {
                for (int c = 0; c < w / 2; ++c) {
                    int b = (c * 8) / (w / 2);
                    uRow[c] = kBarU[b];
                    vRow[c] = kBarV[b];
                }
            }
        }
        bytertc::VideoFrameData fd{};
        fd.buffer_type = bytertc::kVideoBufferTypeRawMemory;
        fd.pixel_format = bytertc::kVideoPixelFormatI420;
        fd.content_type = bytertc::kVideoContentTypeNormalFrame;
        fd.number_of_planes = 3;
        fd.plane_data[0] = yDst;
        fd.plane_data[1] = uDst;
        fd.plane_data[2] = vDst;
        fd.plane_stride[0] = w;
        fd.plane_stride[1] = w / 2;
        fd.plane_stride[2] = w / 2;
        fd.width = w;
        fd.height = h;
        fd.rotation = bytertc::kVideoRotation0;
        fd.timestamp_us = NextMonotonicSteadyUs(lastTs);
        if (ex->pushExternalVideoFrame(bytertc::kStreamIndexScreen, fd) == 0) pushed++;
        std::this_thread::sleep_for(std::chrono::milliseconds(66));
    }

    char headCopy[17] = {0};
    {
        std::lock_guard<std::mutex> lk(engEv.headMu);
        std::memcpy(headCopy, engEv.keyHead, sizeof(headCopy));
    }
    room->unpublishStream(bytertc::kStreamIndexScreen, bytertc::kMediaStreamTypeVideo);
    room->leaveRoom();
    room->destroy();
    ex->registerLocalEncodedVideoFrameObserver(nullptr);
    bytertc::IRTCEngineEx::destroyRTCEngineExMulti(ex);

    return [NSString stringWithFormat:@"C++直推完成: j=%d(st=%d) src=%d aud=%d enc=%d pub=%d(ok=%d) 推=%d 编=%dx%d@%df I:%d/%d(c=%d,%dKB,%s) 发=%df/%dk ss=%d",
            jrc, roomEv.roomState.load(), srcRC, audRC, encRC, pubRC, roomEv.pubOk.load(),
            pushed, roomEv.encW.load(), roomEv.encH.load(), roomEv.encFPS.load(),
            engEv.keyFrames.load(), engEv.encFrames.load(), engEv.codecType.load(),
            engEv.lastKeyBytes.load() / 1024, headCopy,
            roomEv.sentFPS.load(), roomEv.sentKbps.load(), engEv.sendState.load()];
}

BOOL VDVolcClearRoomStreamID(ByteRTCRoomConfig * _Nonnull config) {
    if (!config) return NO;
    config.streamId = nil;
    return config.streamId == nil;
}

@interface VDObjCBisectDelegate : NSObject <ByteRTCEngineDelegate, ByteRTCRoomDelegate> {
@public
    std::atomic<bool> joined;
    std::atomic<int> roomState;
    std::atomic<int> pubOk;
    std::atomic<int> sentKbps;
}
@end

@implementation VDObjCBisectDelegate
- (instancetype)init {
    self = [super init];
    if (self) {
        joined.store(false);
        roomState.store(-999);
        pubOk.store(0);
        sentKbps.store(0);
    }
    return self;
}
- (void)rtcRoom:(ByteRTCRoom *)rtcRoom
    onRoomStateChanged:(NSString *)roomId
               withUid:(NSString *)uid
                 state:(NSInteger)state
             extraInfo:(NSString *)extraInfo {
    (void)rtcRoom; (void)roomId; (void)uid; (void)extraInfo;
    roomState.store(static_cast<int>(state), std::memory_order_relaxed);
    if (state == 0) joined.store(true, std::memory_order_release);
}
- (void)rtcRoom:(ByteRTCRoom *)rtcRoom
    onStreamPublishSuccess:(NSString *)userId
                  isScreen:(BOOL)isScreen {
    (void)rtcRoom; (void)userId;
    if (isScreen) pubOk.store(1, std::memory_order_relaxed);
}
- (void)rtcRoom:(ByteRTCRoom *)rtcRoom
    onLocalStreamStats:(NSString *)streamId
                  info:(ByteRTCStreamInfo *)info
                 stats:(ByteRTCLocalStreamStats *)stats {
    (void)rtcRoom; (void)streamId;
    if (!info.isScreen && info.streamIndex != 1 && !stats.videoStats.isScreen) return;
    sentKbps.store(static_cast<int>(stats.videoStats.sentKBitrate), std::memory_order_relaxed);
}
@end

static NSString *RunSingleObjCBisectCase(NSString *label,
                                         NSString *appID,
                                         NSString *roomID,
                                         NSString *userID,
                                         NSString *token,
                                         int width,
                                         int height,
                                         BOOL clearStreamID,
                                         BOOL enableAudioProps,
                                         BOOL enableAnsAndGain) {
    VDObjCBisectDelegate *del = [[VDObjCBisectDelegate alloc] init];
    ByteRTCEngineConfig *cfg = [[ByteRTCEngineConfig alloc] init];
    cfg.appID = appID;
    ByteRTCEngineEx *eng = (ByteRTCEngineEx *)[ByteRTCEngineEx createRTCEngineExMulti:cfg delegate:del];
    if (!eng) return [NSString stringWithFormat:@"%@:eng=nil", label];

    (void)VDVolcExSetLocalEncodedObserver(eng, 1);
    ByteRTCRoomEx *room = [eng createRTCRoomEx:roomID];
    if (!room) {
        (void)VDVolcExSetLocalEncodedObserver(eng, 0);
        [ByteRTCEngineEx destroyRTCEngineExMulti:eng];
        return [NSString stringWithFormat:@"%@:room=nil", label];
    }

    if (enableAnsAndGain) {
        [eng setAnsMode:ByteRTCAnsModeMedium];
        [eng setCaptureVolume:100];
    }
    if (enableAudioProps) {
        ByteRTCAudioPropertiesConfig *pc = [[ByteRTCAudioPropertiesConfig alloc] init];
        pc.interval = 100;
        pc.enableVad = YES;
        pc.enableSpectrum = NO;
        pc.smooth = 0.35f;
        pc.localMainReportMode = ByteRTCAudioReportModeNormal;
        [eng enableAudioPropertiesReport:pc];
    }

    room.delegate = del;
    ByteRTCUserInfo *ui = [[ByteRTCUserInfo alloc] init];
    ui.userId = userID;
    ByteRTCRoomConfig *rc = [[ByteRTCRoomConfig alloc] init];
    BOOL clearedOK = clearStreamID ? VDVolcClearRoomStreamID(rc) : NO;
    rc.isPublishAudio = NO;
    rc.isPublishVideo = NO;
    rc.isAutoSubscribeAudio = NO;
    rc.isAutoSubscribeVideo = NO;
    int jrc = [room joinRoom:token userInfo:ui userVisibility:YES roomConfig:rc];
    for (int i = 0; i < 60 && !del->joined.load(std::memory_order_acquire); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }

    int audRC = 0;
    int srcRC = VDVolcExConfigureScreenExternal(eng, 1, &audRC);
    int encRC = VDVolcExSetScreenEncoderConfig(eng, width, height, 15, 2500, 0);
    int pubRC = [room publishStream:static_cast<ByteRTCStreamIndex>(1)
                    mediaStreamType:ByteRTCMediaStreamTypeVideo];

    int pushed = 0;
    auto endAt = std::chrono::steady_clock::now() + std::chrono::seconds(7);
    for (int f = 0; std::chrono::steady_clock::now() < endAt; ++f) {
        if (VDVolcExPushTestColorBarFrame(eng, width, height, f) == 0) pushed++;
        std::this_thread::sleep_for(std::chrono::milliseconds(66));
    }

    uint64_t encFrames = 0, keyFrames = 0;
    VDVolcExGetLocalEncodedStats(&encFrames, &keyFrames, nullptr, nullptr, nullptr, 0);

    [room unpublishStream:static_cast<ByteRTCStreamIndex>(1)
          mediaStreamType:ByteRTCMediaStreamTypeVideo];
    room.delegate = nil;
    [room leaveRoom];
    [room destroy];
    VDVolcExSetLocalEncodedObserver(eng, 0);
    VDVolcExResetScreenVideoState();
    [ByteRTCEngineEx destroyRTCEngineExMulti:eng];

    return [NSString stringWithFormat:@"%@(nil=%d,j=%d/%d,s=%d,e=%d,p=%d/%d,推=%d,I=%llu/%llu,发=%dk)",
            label, clearedOK ? 1 : 0, jrc, del->roomState.load(), srcRC, encRC,
            pubRC, del->pubOk.load(), pushed,
            (unsigned long long)keyFrames, (unsigned long long)encFrames,
            del->sentKbps.load()];
}

NSString * _Nonnull VDVolcExRunObjCBisectTest(NSString * _Nonnull appID,
                                              NSString * _Nonnull roomID,
                                              NSString * _Nonnull userID,
                                              NSString * _Nonnull token) {
    NSString *b = RunSingleObjCBisectCase(@"B1280", appID, roomID, userID, token, 1280, 720, YES, NO, NO);
    std::this_thread::sleep_for(std::chrono::milliseconds(1500));
    NSString *c = RunSingleObjCBisectCase(@"C1360", appID, roomID, userID, token, 1360, 768, NO, NO, NO);
    std::this_thread::sleep_for(std::chrono::milliseconds(1500));
    NSString *d = RunSingleObjCBisectCase(@"D1440", appID, roomID, userID, token, 1440, 810, YES, YES, NO);
    std::this_thread::sleep_for(std::chrono::milliseconds(1500));
    NSString *e = RunSingleObjCBisectCase(@"E1600", appID, roomID, userID, token, 1600, 900, YES, NO, YES);
    return [NSString stringWithFormat:@"ObjC二分完成: %@ | %@ | %@ | %@", b, c, d, e];
}

int VDVolcExPushScreenVideoFrame(ByteRTCEngine * _Nonnull engine,
                                 CVPixelBufferRef _Nonnull pixelBuffer,
                                 CMTime timestamp,
                                 int rotationDegrees,
                                 int * _Nullable outNonBlack) {
    (void)timestamp;
    if (outNonBlack) *outNonBlack = 0;
    if (!engine || !pixelBuffer) {
        return -2;
    }
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        return -201;
    }

    CachedI420Frame &cache = ScreenFrameCache();
    std::lock_guard<std::mutex> lock(cache.mu);
    int w = 0;
    int h = 0;
    if (!ConvertPixelBufferToI420(pixelBuffer, cache.data, w, h)) {
        return -2;
    }
    cache.width = w;
    cache.height = h;
    cache.rotation = ToVolcRotation(rotationDegrees);
    if (outNonBlack) {
        *outNonBlack = SampleI420NonBlack(cache.data, w, h) ? 1 : 0;
    }
    return PushCachedI420Locked(ex, cache);
}

int VDVolcExPushTestColorBarFrame(ByteRTCEngine * _Nonnull engine,
                                  int width,
                                  int height,
                                  int frameIndex) {
    if (!engine) {
        return -2;
    }
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        return -201;
    }
    const int evenW = width & ~1;
    const int evenH = height & ~1;
    if (evenW < 16 || evenH < 16 || evenW > 4096 || evenH > 4096) {
        return -2;
    }

    // 8 standard BT.601 color bars: white, yellow, cyan, green, magenta, red, blue, dark gray
    static const uint8_t kBarY[8] = { 235, 210, 170, 145, 106,  81,  41,  64 };
    static const uint8_t kBarU[8] = { 128,  16, 166,  54, 202,  90, 240, 128 };
    static const uint8_t kBarV[8] = { 128, 146,  16,  34, 222, 240, 110, 128 };

    CachedI420Frame &cache = ScreenFrameCache();
    std::lock_guard<std::mutex> lock(cache.mu);
    const size_t yArea = static_cast<size_t>(evenW) * static_cast<size_t>(evenH);
    const int halfW = evenW / 2;
    const int halfH = evenH / 2;
    const size_t uvArea = static_cast<size_t>(halfW) * static_cast<size_t>(halfH);
    cache.data.resize(yArea + uvArea * 2);
    uint8_t *yDst = cache.data.data();
    uint8_t *uDst = yDst + yArea;
    uint8_t *vDst = uDst + uvArea;

    const int bandY = (frameIndex * 12) % evenH;
    const int bandH = std::max(16, evenH / 16);

    for (int row = 0; row < evenH; ++row) {
        uint8_t *yRow = yDst + static_cast<size_t>(row) * evenW;
        const bool inBand = (row >= bandY && row < bandY + bandH);
        if (inBand) {
            std::memset(yRow, 235, static_cast<size_t>(evenW));
        } else {
            for (int col = 0; col < evenW; ++col) {
                int bar = (col * 8) / evenW;
                if (bar > 7) bar = 7;
                yRow[col] = kBarY[bar];
            }
        }
    }
    for (int row = 0; row < halfH; ++row) {
        uint8_t *uRow = uDst + static_cast<size_t>(row) * halfW;
        uint8_t *vRow = vDst + static_cast<size_t>(row) * halfW;
        const int fullRow = row * 2;
        const bool inBand = (fullRow >= bandY && fullRow < bandY + bandH);
        if (inBand) {
            std::memset(uRow, 128, static_cast<size_t>(halfW));
            std::memset(vRow, 128, static_cast<size_t>(halfW));
        } else {
            for (int col = 0; col < halfW; ++col) {
                int bar = (col * 8) / halfW;
                if (bar > 7) bar = 7;
                uRow[col] = kBarU[bar];
                vRow[col] = kBarV[bar];
            }
        }
    }

    cache.width = evenW;
    cache.height = evenH;
    cache.rotation = bytertc::kVideoRotation0;
    return PushCachedI420Locked(ex, cache);
}

int VDVolcExResendLastScreenVideoFrame(ByteRTCEngine * _Nonnull engine) {
    if (!engine) {
        return -2;
    }
    bytertc::IRTCEngineEx *ex = VDGetNativeEngineEx(engine);
    if (!ex) {
        return -201;
    }

    CachedI420Frame &cache = ScreenFrameCache();
    std::lock_guard<std::mutex> lock(cache.mu);
    if (cache.width < 2 || cache.height < 2 || cache.data.empty()) {
        return 0;
    }
    return PushCachedI420Locked(ex, cache);
}

void VDVolcExResetScreenVideoState(void) {
    CachedI420Frame &cache = ScreenFrameCache();
    std::lock_guard<std::mutex> lock(cache.mu);
    cache.data.clear();
    cache.data.shrink_to_fit();
    cache.width = 0;
    cache.height = 0;
    cache.rotation = bytertc::kVideoRotation0;
}
