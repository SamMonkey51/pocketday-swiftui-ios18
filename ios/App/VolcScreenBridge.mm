#import "VoiceBridge.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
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

inline NSString *SafeNSString(const char *s) {
    return s ? [NSString stringWithUTF8String:s] ?: @"" : @"";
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

struct VolcCppCore;

class VolcCppEngineHandler final
    : public bytertc::IRTCEngineEventHandler,
      public bytertc::ILocalEncodedVideoFrameObserver {
public:
    explicit VolcCppEngineHandler(std::weak_ptr<VolcCppCore> core) : core_(std::move(core)) {}

    void resetStats() {
        encodedFrames.store(0, std::memory_order_relaxed);
        keyframes.store(0, std::memory_order_relaxed);
        lastCodecType.store(0, std::memory_order_relaxed);
        lastKeyBytes.store(0, std::memory_order_relaxed);
        std::lock_guard<std::mutex> lk(headMu);
        lastKeyHeadHex[0] = '\0';
    }

    void onLocalEncodedVideoFrame(bytertc::IVideoSource *, const bytertc::IEncodedVideoFrame &frame) override;
    void onFirstRemoteVideoFrameRendered(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                         const bytertc::VideoFrameInfo &info) override;
    void onVideoFrameSendStateChanged(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                      const bytertc::RtcUser &user, bytertc::FirstFrameSendState state) override;
    void onRemoteVideoStateChanged(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                   bytertc::RemoteVideoState state,
                                   bytertc::RemoteVideoStateChangeReason reason) override;
    void onLocalAudioPropertiesReport(const bytertc::LocalAudioPropertiesInfo *infos, int count) override;
    void onRemoteAudioPropertiesReport(const bytertc::RemoteAudioPropertiesInfo *infos, int count,
                                       int total_remote_volume) override;

    std::atomic<uint64_t> encodedFrames{0};
    std::atomic<uint64_t> keyframes{0};
    std::atomic<int> lastCodecType{0};
    std::atomic<int> lastKeyBytes{0};
    std::mutex headMu;
    char lastKeyHeadHex[17] = {0};

private:
    std::weak_ptr<VolcCppCore> core_;
};

class VolcCppRoomHandler final : public bytertc::IRTCRoomEventHandler {
public:
    explicit VolcCppRoomHandler(std::weak_ptr<VolcCppCore> core) : core_(std::move(core)) {}

    void onRoomStateChanged(const char *room_id, const char *uid, int state, const char *extra_info) override;
    void onUserPublishStreamVideo(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                  bool is_publish) override;
    void onUserPublishStreamAudio(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                  bool is_publish) override;
    void onUserVisibilityChanged(bool current_user_visibility,
                                 bytertc::UserVisibilityChangeError error_code) override;
    void onStreamPublishSuccess(const char *user_id, bool is_screen) override;
    void onLocalStreamStats(const char *stream_id, const bytertc::StreamInfo &stream_info,
                            const bytertc::LocalStreamStats &stats) override;
    void onVideoPublishStateChanged(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                    bytertc::PublishState state,
                                    bytertc::PublishStateChangeReason reason) override;
    void onAudioPublishStateChanged(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                    bytertc::PublishState state,
                                    bytertc::PublishStateChangeReason reason) override;
    void onVideoSubscribeStateChanged(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                      bytertc::SubscribeState state,
                                      bytertc::SubscribeStateChangeReason reason) override;
    void onAudioSubscribeStateChanged(const char *stream_id, const bytertc::StreamInfo &stream_info,
                                      bytertc::SubscribeState state,
                                      bytertc::SubscribeStateChangeReason reason) override;
    void onUserLeave(const char *uid, bytertc::UserOfflineReason reason) override;

private:
    std::weak_ptr<VolcCppCore> core_;
};

struct VolcCppCore {
    std::atomic<bool> closed{false};
    std::atomic<bool> screenPublished{false};
    std::mutex delegateMu;
    __weak VDVolcCppClient *owner = nil;
    __weak id<VDVolcCppClientDelegate> delegate = nil;

    std::mutex opMu;
    bytertc::IRTCEngineEx *engine = nullptr;
    bytertc::IRTCRoomEx *room = nullptr;
    std::unique_ptr<VolcCppEngineHandler> engHandler;
    std::unique_ptr<VolcCppRoomHandler> roomHandler;

    CachedI420Frame frameCache;

    bool snapshotCallbackTarget(VDVolcCppClient * __strong *outOwner,
                                id<VDVolcCppClientDelegate> __strong *outDelegate) {
        if (closed.load(std::memory_order_acquire)) {
            return false;
        }
        std::lock_guard<std::mutex> lk(delegateMu);
        if (closed.load(std::memory_order_relaxed)) {
            return false;
        }
        VDVolcCppClient *strongOwner = owner;
        id<VDVolcCppClientDelegate> strongDel = delegate;
        if (!strongOwner || !strongDel) {
            return false;
        }
        *outOwner = strongOwner;
        *outDelegate = strongDel;
        return true;
    }
};

void VolcCppEngineHandler::onLocalEncodedVideoFrame(bytertc::IVideoSource *, const bytertc::IEncodedVideoFrame &frame) {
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

void VolcCppEngineHandler::onFirstRemoteVideoFrameRendered(const char *stream_id,
                                                           const bytertc::StreamInfo &,
                                                           const bytertc::VideoFrameInfo &) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onFirstRemoteVideoFrameRendered:)]) {
            [del volcClient:owner onFirstRemoteVideoFrameRendered:SafeNSString(stream_id)];
        }
    }
}

void VolcCppEngineHandler::onVideoFrameSendStateChanged(const char *stream_id,
                                                        const bytertc::StreamInfo &info,
                                                        const bytertc::RtcUser &,
                                                        bytertc::FirstFrameSendState state) {
    auto core = core_.lock();
    if (!core) return;
    const BOOL isScreen = (info.is_screen || info.stream_index == static_cast<int>(bytertc::kStreamIndexScreen)) ? YES : NO;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onVideoFrameSendStateChanged:isScreen:state:)]) {
            [del volcClient:owner
                onVideoFrameSendStateChanged:SafeNSString(stream_id)
                                    isScreen:isScreen
                                       state:static_cast<NSInteger>(state)];
        }
    }
}

void VolcCppEngineHandler::onRemoteVideoStateChanged(const char *stream_id,
                                                     const bytertc::StreamInfo &,
                                                     bytertc::RemoteVideoState state,
                                                     bytertc::RemoteVideoStateChangeReason reason) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onRemoteVideoStateChanged:state:reason:)]) {
            [del volcClient:owner
                onRemoteVideoStateChanged:SafeNSString(stream_id)
                                    state:static_cast<NSInteger>(state)
                                   reason:static_cast<NSInteger>(reason)];
        }
    }
}

void VolcCppEngineHandler::onLocalAudioPropertiesReport(const bytertc::LocalAudioPropertiesInfo *infos, int count) {
    auto core = core_.lock();
    if (!core || !infos || count <= 0) return;
    int maxDB = -100;
    int maxLinear = 0;
    BOOL detectedVAD = NO;
    for (int i = 0; i < count; ++i) {
        const auto &p = infos[i].audio_properties_info;
        if (p.nonlinear_volume > maxDB) maxDB = p.nonlinear_volume;
        if (p.linear_volume > maxLinear) maxLinear = p.linear_volume;
        if (p.vad == 1) detectedVAD = YES;
    }
    const int clampedDB = std::min(std::max(maxDB, -100), 0);
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onLocalAudioLevelDB:linearVolume:vad:)]) {
            [del volcClient:owner onLocalAudioLevelDB:clampedDB linearVolume:maxLinear vad:detectedVAD];
        }
    }
}

void VolcCppEngineHandler::onRemoteAudioPropertiesReport(const bytertc::RemoteAudioPropertiesInfo *infos,
                                                         int count, int) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if (![del respondsToSelector:@selector(volcClient:onRemoteSpeakingUsers:)]) return;
        NSMutableArray<NSString *> *speaking = [NSMutableArray array];
        if (infos && count > 0) {
            for (int i = 0; i < count; ++i) {
                const auto &p = infos[i].audio_properties_info;
                if (p.linear_volume >= 18 || p.nonlinear_volume >= -48) {
                    NSString *uid = SafeNSString(infos[i].stream_info.user_id);
                    if (uid.length > 0) {
                        [speaking addObject:uid];
                    }
                }
            }
        }
        [del volcClient:owner onRemoteSpeakingUsers:speaking];
    }
}

void VolcCppRoomHandler::onRoomStateChanged(const char *room_id, const char *uid, int state, const char *) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onRoomStateChanged:uid:state:)]) {
            [del volcClient:owner
                onRoomStateChanged:SafeNSString(room_id)
                               uid:SafeNSString(uid)
                             state:static_cast<NSInteger>(state)];
        }
    }
}

void VolcCppRoomHandler::onUserPublishStreamVideo(const char *stream_id,
                                                  const bytertc::StreamInfo &info,
                                                  bool is_publish) {
    auto core = core_.lock();
    if (!core) return;
    const BOOL isScreen = (info.is_screen || info.stream_index == static_cast<int>(bytertc::kStreamIndexScreen)) ? YES : NO;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onUserPublishStreamVideo:userId:isScreen:isPublish:)]) {
            [del volcClient:owner
                onUserPublishStreamVideo:SafeNSString(stream_id)
                                  userId:SafeNSString(info.user_id)
                                isScreen:isScreen
                               isPublish:is_publish ? YES : NO];
        }
    }
}

void VolcCppRoomHandler::onUserPublishStreamAudio(const char *stream_id,
                                                  const bytertc::StreamInfo &info,
                                                  bool is_publish) {
    auto core = core_.lock();
    if (!core) return;
    const BOOL isScreen = (info.is_screen || info.stream_index == static_cast<int>(bytertc::kStreamIndexScreen)) ? YES : NO;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onUserPublishStreamAudio:userId:isScreen:isPublish:)]) {
            [del volcClient:owner
                onUserPublishStreamAudio:SafeNSString(stream_id)
                                  userId:SafeNSString(info.user_id)
                                isScreen:isScreen
                               isPublish:is_publish ? YES : NO];
        }
    }
}

void VolcCppRoomHandler::onUserVisibilityChanged(bool current_user_visibility,
                                                 bytertc::UserVisibilityChangeError error_code) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onUserVisibilityChanged:errorCode:)]) {
            [del volcClient:owner
                onUserVisibilityChanged:current_user_visibility ? YES : NO
                              errorCode:static_cast<NSInteger>(error_code)];
        }
    }
}

void VolcCppRoomHandler::onStreamPublishSuccess(const char *user_id, bool is_screen) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onStreamPublishSuccess:isScreen:)]) {
            [del volcClient:owner onStreamPublishSuccess:SafeNSString(user_id) isScreen:is_screen ? YES : NO];
        }
    }
}

void VolcCppRoomHandler::onLocalStreamStats(const char *,
                                            const bytertc::StreamInfo &info,
                                            const bytertc::LocalStreamStats &stats) {
    const bool isScreen = info.is_screen ||
                          info.stream_index == static_cast<int>(bytertc::kStreamIndexScreen) ||
                          stats.video_stats.is_screen;
    if (!isScreen) return;
    auto core = core_.lock();
    if (!core) return;
    const auto &v = stats.video_stats;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onLocalScreenStatsWidth:height:inFPS:encFPS:encKbps:sentFPS:sentKbps:)]) {
            [del volcClient:owner
                onLocalScreenStatsWidth:v.encoded_frame_width
                                 height:v.encoded_frame_height
                                  inFPS:v.input_frame_rate
                                 encFPS:v.encoder_output_frame_rate
                                encKbps:v.encoded_bitrate
                                sentFPS:v.sent_frame_rate
                               sentKbps:static_cast<NSInteger>(v.sent_kbitrate + 0.5f)];
        }
    }
}

void VolcCppRoomHandler::onVideoPublishStateChanged(const char *stream_id,
                                                    const bytertc::StreamInfo &info,
                                                    bytertc::PublishState state,
                                                    bytertc::PublishStateChangeReason reason) {
    auto core = core_.lock();
    if (!core) return;
    const BOOL isScreen = (info.is_screen || info.stream_index == static_cast<int>(bytertc::kStreamIndexScreen)) ? YES : NO;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onVideoPublishStateChanged:isScreen:state:reason:)]) {
            [del volcClient:owner
                onVideoPublishStateChanged:SafeNSString(stream_id)
                                  isScreen:isScreen
                                     state:static_cast<NSInteger>(state)
                                    reason:static_cast<NSInteger>(reason)];
        }
    }
}

void VolcCppRoomHandler::onAudioPublishStateChanged(const char *stream_id,
                                                    const bytertc::StreamInfo &info,
                                                    bytertc::PublishState state,
                                                    bytertc::PublishStateChangeReason reason) {
    auto core = core_.lock();
    if (!core) return;
    const BOOL isScreen = (info.is_screen || info.stream_index == static_cast<int>(bytertc::kStreamIndexScreen)) ? YES : NO;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onAudioPublishStateChanged:isScreen:state:reason:)]) {
            [del volcClient:owner
                onAudioPublishStateChanged:SafeNSString(stream_id)
                                  isScreen:isScreen
                                     state:static_cast<NSInteger>(state)
                                    reason:static_cast<NSInteger>(reason)];
        }
    }
}

void VolcCppRoomHandler::onVideoSubscribeStateChanged(const char *stream_id,
                                                      const bytertc::StreamInfo &,
                                                      bytertc::SubscribeState state,
                                                      bytertc::SubscribeStateChangeReason reason) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onVideoSubscribeStateChanged:state:reason:)]) {
            [del volcClient:owner
                onVideoSubscribeStateChanged:SafeNSString(stream_id)
                                       state:static_cast<NSInteger>(state)
                                      reason:static_cast<NSInteger>(reason)];
        }
    }
}

void VolcCppRoomHandler::onAudioSubscribeStateChanged(const char *stream_id,
                                                      const bytertc::StreamInfo &,
                                                      bytertc::SubscribeState state,
                                                      bytertc::SubscribeStateChangeReason reason) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onAudioSubscribeStateChanged:state:reason:)]) {
            [del volcClient:owner
                onAudioSubscribeStateChanged:SafeNSString(stream_id)
                                       state:static_cast<NSInteger>(state)
                                      reason:static_cast<NSInteger>(reason)];
        }
    }
}

void VolcCppRoomHandler::onUserLeave(const char *uid, bytertc::UserOfflineReason reason) {
    auto core = core_.lock();
    if (!core) return;
    @autoreleasepool {
        VDVolcCppClient *owner = nil;
        id<VDVolcCppClientDelegate> del = nil;
        if (!core->snapshotCallbackTarget(&owner, &del)) return;
        if ([del respondsToSelector:@selector(volcClient:onUserLeave:reason:)]) {
            [del volcClient:owner onUserLeave:SafeNSString(uid) reason:static_cast<NSInteger>(reason)];
        }
    }
}

}  // namespace

@interface VDVolcCppClient () {
    std::shared_ptr<VolcCppCore> _core;
}
@end

@implementation VDVolcCppClient

+ (nullable instancetype)clientWithAppID:(NSString *)appID
                                  roomID:(NSString *)roomID
                                  userID:(NSString *)userID
                                   token:(NSString *)token
                                 visible:(BOOL)visible
                                delegate:(id<VDVolcCppClientDelegate>)delegate
                               outStatus:(nullable int32_t *)outStatus {
    if (outStatus) *outStatus = -201;
    const char *cApp = appID.UTF8String;
    const char *cRoom = roomID.UTF8String;
    const char *cUser = userID.UTF8String;
    const char *cTok = token.UTF8String;
    if (!cApp || !cRoom || !cUser || !cTok || cApp[0] == '\0' || cRoom[0] == '\0' || cUser[0] == '\0') {
        if (outStatus) *outStatus = -2;
        return nil;
    }

    VDVolcCppClient *client = [[VDVolcCppClient alloc] init];
    if (!client) return nil;

    auto core = std::make_shared<VolcCppCore>();
    core->owner = client;
    core->delegate = delegate;
    core->engHandler = std::make_unique<VolcCppEngineHandler>(core);
    core->roomHandler = std::make_unique<VolcCppRoomHandler>(core);

    bytertc::EngineConfig cfg{};
    cfg.app_id = cApp;
    bytertc::IRTCEngineEx *ex = bytertc::IRTCEngineEx::createRTCEngineExMulti(cfg, core->engHandler.get());
    if (!ex) {
        if (outStatus) *outStatus = -201;
        return nil;
    }
    ex->registerLocalEncodedVideoFrameObserver(core->engHandler.get());

    bytertc::IRTCRoomEx *room = ex->createRTCRoomEx(cRoom);
    if (!room) {
        ex->registerLocalEncodedVideoFrameObserver(nullptr);
        bytertc::IRTCEngineEx::destroyRTCEngineExMulti(ex);
        if (outStatus) *outStatus = -202;
        return nil;
    }
    room->setRTCRoomEventHandler(core->roomHandler.get());

    core->engine = ex;
    core->room = room;
    client->_core = core;

    bytertc::UserInfo ui{};
    ui.uid = cUser;
    bytertc::RTCRoomConfig rc{};
    rc.is_auto_publish_audio = false;
    rc.is_auto_publish_video = false;
    rc.is_auto_subscribe_audio = false;
    rc.is_auto_subscribe_video = false;
    const int jrc = room->joinRoom(cTok, ui, visible ? true : false, rc);
    if (outStatus) *outStatus = jrc;
    if (jrc != 0) {
        [client destroyBlocking];
        return nil;
    }
    return client;
}

- (void)detach {
    auto core = _core;
    if (!core) return;
    std::lock_guard<std::mutex> lk(core->delegateMu);
    core->closed.store(true, std::memory_order_release);
    core->delegate = nil;
    core->owner = nil;
}

- (void)destroyBlocking {
    [self detach];
    auto core = _core;
    if (!core) return;

    bytertc::IRTCRoomEx *localRoom = nullptr;
    bytertc::IRTCEngineEx *localEngine = nullptr;
    const bool wasScreenPublished = core->screenPublished.exchange(false, std::memory_order_acq_rel);
    {
        std::lock_guard<std::mutex> lk(core->opMu);
        localRoom = core->room;
        core->room = nullptr;
        localEngine = core->engine;
        core->engine = nullptr;
    }

    // Perform blocking SDK teardown outside opMu & delegateMu so SDK internal threads can never deadlock.
    if (localRoom) {
        if (wasScreenPublished) {
            localRoom->unpublishStream(bytertc::kStreamIndexScreen, bytertc::kMediaStreamTypeBoth);
        }
        localRoom->setRTCRoomEventHandler(nullptr);
        localRoom->leaveRoom();
        localRoom->destroy();
    }
    if (localEngine) {
        localEngine->stopAudioCapture();
        localEngine->registerLocalEncodedVideoFrameObserver(nullptr);
        bytertc::IRTCEngineEx::destroyRTCEngineExMulti(localEngine);
    }

    // Destroy C++ event handlers under opMu only after SDK teardown completes.
    {
        std::lock_guard<std::mutex> lk(core->opMu);
        core->roomHandler.reset();
        core->engHandler.reset();
    }

    {
        std::lock_guard<std::mutex> flk(core->frameCache.mu);
        core->frameCache.data.clear();
        core->frameCache.data.shrink_to_fit();
        core->frameCache.width = 0;
        core->frameCache.height = 0;
        core->frameCache.rotation = bytertc::kVideoRotation0;
    }
}

- (void)dealloc {
    [self destroyBlocking];
}

- (int32_t)setUserVisibility:(BOOL)visible {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->room) return -201;
    return core->room->setUserVisibility(visible ? true : false);
}

- (int32_t)updateToken:(NSString *)token {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire) || !token.length) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->room) return -201;
    return core->room->updateToken(token.UTF8String);
}

- (int32_t)setAnsMode:(int32_t)ansMode {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return core->engine->setAnsMode(static_cast<bytertc::AnsMode>(ansMode));
}

- (int32_t)setCaptureVolume:(int32_t)volume {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return core->engine->setCaptureVolume(volume);
}

- (int32_t)setPlaybackVolume:(int32_t)volume {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return core->engine->setPlaybackVolume(volume);
}

- (int32_t)setRemoteAudioPlaybackVolume:(NSString *)streamID volume:(int32_t)volume {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire) || !streamID.length) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return core->engine->setRemoteAudioPlaybackVolume(streamID.UTF8String, volume);
}

- (int32_t)enableAudioPropertiesReportWithIntervalMs:(int32_t)intervalMs
                                           enableVad:(BOOL)enableVad
                                              smooth:(float)smooth {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    bytertc::AudioPropertiesConfig cfg{};
    cfg.interval = intervalMs;
    cfg.enable_spectrum = false;
    cfg.enable_vad = enableVad ? true : false;
    cfg.smooth = smooth;
    cfg.local_main_report_mode = bytertc::kAudioReportModeNormal;
    return core->engine->enableAudioPropertiesReport(cfg);
}

- (int32_t)startAudioCapture {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return core->engine->startAudioCapture();
}

- (int32_t)stopAudioCapture {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return core->engine->stopAudioCapture();
}

- (int32_t)publishMainAudio:(BOOL)publish {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->room) return -201;
    return core->room->publishStreamAudio(publish ? true : false);
}

- (int32_t)subscribeStreamAudio:(NSString *)streamID subscribe:(BOOL)subscribe {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire) || !streamID.length) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->room) return -201;
    return core->room->subscribeStreamAudio(streamID.UTF8String, subscribe ? true : false);
}

- (int32_t)subscribeStreamVideo:(NSString *)streamID subscribe:(BOOL)subscribe {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire) || !streamID.length) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->room) return -201;
    return core->room->subscribeStreamVideo(streamID.UTF8String, subscribe ? true : false);
}

- (int32_t)setRemoteVideoCanvas:(NSString *)streamID
                           view:(nullable UIView *)view
                     fillScreen:(BOOL)fillScreen {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire) || !streamID.length) return -201;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    bytertc::VideoCanvas canvas{};
    canvas.view = view ? (__bridge void *)view : nullptr;
    canvas.render_mode = fillScreen ? bytertc::kRenderModeHidden : bytertc::kRenderModeFit;
    canvas.background_color = 0;
    return core->engine->setRemoteVideoCanvas(streamID.UTF8String, canvas);
}

- (int32_t)configureScreenExternalWithContentCategory:(int32_t)contentCategory
                                         includeAudio:(BOOL)includeAudio
                                           outAudioRC:(nullable int32_t *)outAudioRC {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) {
        if (outAudioRC) *outAudioRC = -201;
        return -201;
    }
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) {
        if (outAudioRC) *outAudioRC = -201;
        return -201;
    }

    if (includeAudio) {
        core->engine->setScreenAudioSourceType(bytertc::kAudioSourceTypeExternal);
    }

    bytertc::VideoSourceConfig srcCfg{};
    srcCfg.source_type = bytertc::kVideoSourceTypeExternal;
    srcCfg.content_category = (contentCategory == 0)
        ? bytertc::kVideoContentCategoryCamera
        : bytertc::kVideoContentCategoryScreen;
    const int videoRC = core->engine->setVideoSource(bytertc::kStreamIndexScreen, srcCfg);

    bytertc::AudioContentTypeConfig audioCfg{};
    audioCfg.has_mic = false;
    audioCfg.has_screen_audio = true;
    audioCfg.has_media_player = false;
    const int audioRC = core->engine->setAudioContentType(bytertc::kStreamIndexScreen, audioCfg);
    if (outAudioRC) {
        *outAudioRC = audioRC;
    }
    return videoRC;
}

- (int32_t)setScreenEncoderWidth:(int32_t)width
                          height:(int32_t)height
                       frameRate:(int32_t)frameRate
                  maxBitrateKbps:(int32_t)maxBitrateKbps
              keyFrameIntervalMs:(int32_t)keyFrameIntervalMs {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    const int evenW = width & ~1;
    const int evenH = height & ~1;
    if (evenW < 2 || evenH < 2 || frameRate <= 0) return -2;

    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    bytertc::VideoEncoderConfig cfg{};
    cfg.width = evenW;
    cfg.height = evenH;
    cfg.frame_rate = frameRate;
    cfg.max_bitrate = maxBitrateKbps;
    cfg.min_bitrate = 0;
    cfg.key_frame_interval_ms = keyFrameIntervalMs > 0 ? keyFrameIntervalMs : 0;
    cfg.encoder_preference = bytertc::kVideoEncodePreferenceFramerate;
    return core->engine->setVideoEncoderConfig(bytertc::kStreamIndexScreen, &cfg, 1);
}

- (int32_t)publishScreenVideo:(BOOL)includeVideo audio:(BOOL)includeAudio {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    if (!includeVideo && !includeAudio) return 0;
    const bytertc::MediaStreamType mt = (includeVideo && includeAudio)
        ? bytertc::kMediaStreamTypeBoth
        : (includeVideo ? bytertc::kMediaStreamTypeVideo : bytertc::kMediaStreamTypeAudio);
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->room) return -201;
    if (includeAudio && core->engine) {
        core->engine->setScreenAudioSourceType(bytertc::kAudioSourceTypeExternal);
    }
    const int rc = core->room->publishStream(bytertc::kStreamIndexScreen, mt);
    if (rc == 0) {
        core->screenPublished.store(true, std::memory_order_release);
    }
    return rc;
}

- (int32_t)unpublishScreenVideo:(BOOL)includeVideo audio:(BOOL)includeAudio {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    if (!includeVideo && !includeAudio) return 0;
    const bytertc::MediaStreamType mt = (includeVideo && includeAudio)
        ? bytertc::kMediaStreamTypeBoth
        : (includeVideo ? bytertc::kMediaStreamTypeVideo : bytertc::kMediaStreamTypeAudio);
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->room) return -201;
    if (includeVideo && includeAudio) {
        core->screenPublished.store(false, std::memory_order_release);
    }
    return core->room->unpublishStream(bytertc::kStreamIndexScreen, mt);
}

- (int32_t)pushScreenPixelBuffer:(CVPixelBufferRef)pixelBuffer
                 rotationDegrees:(int32_t)rotationDegrees
                     outNonBlack:(nullable int32_t *)outNonBlack {
    if (outNonBlack) *outNonBlack = 0;
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire) || !pixelBuffer) return -2;

    std::lock_guard<std::mutex> flk(core->frameCache.mu);
    int w = 0, h = 0;
    if (!ConvertPixelBufferToI420(pixelBuffer, core->frameCache.data, w, h)) {
        return -2;
    }
    core->frameCache.width = w;
    core->frameCache.height = h;
    core->frameCache.rotation = ToVolcRotation(rotationDegrees);
    if (outNonBlack) {
        *outNonBlack = SampleI420NonBlack(core->frameCache.data, w, h) ? 1 : 0;
    }

    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return PushCachedI420Locked(core->engine, core->frameCache);
}

- (int32_t)pushScreenColorBarWidth:(int32_t)width
                            height:(int32_t)height
                        frameIndex:(int32_t)frameIndex {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire)) return -201;
    const int evenW = width & ~1;
    const int evenH = height & ~1;
    if (evenW < 16 || evenH < 16 || evenW > 4096 || evenH > 4096) return -2;

    static const uint8_t kBarY[8] = { 235, 210, 170, 145, 106,  81,  41,  64 };
    static const uint8_t kBarU[8] = { 128,  16, 166,  54, 202,  90, 240, 128 };
    static const uint8_t kBarV[8] = { 128, 146,  16,  34, 222, 240, 110, 128 };

    std::lock_guard<std::mutex> flk(core->frameCache.mu);
    const size_t yArea = static_cast<size_t>(evenW) * static_cast<size_t>(evenH);
    const int halfW = evenW / 2;
    const int halfH = evenH / 2;
    const size_t uvArea = static_cast<size_t>(halfW) * static_cast<size_t>(halfH);
    core->frameCache.data.resize(yArea + uvArea * 2);
    uint8_t *yDst = core->frameCache.data.data();
    uint8_t *uDst = yDst + yArea;
    uint8_t *vDst = uDst + uvArea;

    const int bandY = (frameIndex * 12) % evenH;
    const int bandH = std::max(16, evenH / 16);
    for (int row = 0; row < evenH; ++row) {
        uint8_t *yRow = yDst + static_cast<size_t>(row) * evenW;
        if (row >= bandY && row < bandY + bandH) {
            std::memset(yRow, 235, static_cast<size_t>(evenW));
        } else {
            for (int col = 0; col < evenW; ++col) {
                int bar = std::min(7, (col * 8) / evenW);
                yRow[col] = kBarY[bar];
            }
        }
    }
    for (int row = 0; row < halfH; ++row) {
        uint8_t *uRow = uDst + static_cast<size_t>(row) * halfW;
        uint8_t *vRow = vDst + static_cast<size_t>(row) * halfW;
        const int fullRow = row * 2;
        if (fullRow >= bandY && fullRow < bandY + bandH) {
            std::memset(uRow, 128, static_cast<size_t>(halfW));
            std::memset(vRow, 128, static_cast<size_t>(halfW));
        } else {
            for (int col = 0; col < halfW; ++col) {
                int bar = std::min(7, (col * 8) / halfW);
                uRow[col] = kBarU[bar];
                vRow[col] = kBarV[bar];
            }
        }
    }
    core->frameCache.width = evenW;
    core->frameCache.height = evenH;
    core->frameCache.rotation = bytertc::kVideoRotation0;

    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;
    return PushCachedI420Locked(core->engine, core->frameCache);
}

- (int32_t)pushScreenAudioPCM:(NSData *)pcmData {
    auto core = _core;
    if (!core || core->closed.load(std::memory_order_acquire) || !pcmData.length) return -2;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engine) return -201;

    bytertc::AudioFrameBuilder builder{};
    builder.sample_rate = bytertc::kAudioSampleRate48000;
    builder.channel = bytertc::kAudioChannelStereo;
    builder.data = const_cast<uint8_t *>(static_cast<const uint8_t *>(pcmData.bytes));
    builder.data_size = static_cast<int64_t>(pcmData.length);
    builder.deep_copy = false;
    bytertc::IAudioFrame *frame = bytertc::buildAudioFrame(builder);
    if (!frame) return -1;
    const int rc = core->engine->pushScreenAudioFrame(frame);
    frame->release();
    return rc;
}

- (void)resetScreenVideoState {
    auto core = _core;
    if (!core) return;
    std::lock_guard<std::mutex> flk(core->frameCache.mu);
    core->frameCache.data.clear();
    core->frameCache.data.shrink_to_fit();
    core->frameCache.width = 0;
    core->frameCache.height = 0;
    core->frameCache.rotation = bytertc::kVideoRotation0;
}

- (void)resetLocalEncodedStats {
    auto core = _core;
    if (!core) return;
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engHandler) return;
    core->engHandler->resetStats();
}

- (void)getLocalEncodedFrames:(nullable uint64_t *)outFrames
                    keyframes:(nullable uint64_t *)outKeyframes
                    codecType:(nullable int32_t *)outCodecType
                 lastKeyBytes:(nullable int32_t *)outLastKeyBytes
                   keyHeadHex:(nullable char *)outKeyHeadHex
                     capacity:(int32_t)keyHeadHexCap {
    auto core = _core;
    if (!core) {
        if (outFrames) *outFrames = 0;
        if (outKeyframes) *outKeyframes = 0;
        if (outCodecType) *outCodecType = 0;
        if (outLastKeyBytes) *outLastKeyBytes = 0;
        if (outKeyHeadHex && keyHeadHexCap > 0) outKeyHeadHex[0] = '\0';
        return;
    }
    std::lock_guard<std::mutex> lk(core->opMu);
    if (!core->engHandler) {
        if (outFrames) *outFrames = 0;
        if (outKeyframes) *outKeyframes = 0;
        if (outCodecType) *outCodecType = 0;
        if (outLastKeyBytes) *outLastKeyBytes = 0;
        if (outKeyHeadHex && keyHeadHexCap > 0) outKeyHeadHex[0] = '\0';
        return;
    }
    auto &obs = *core->engHandler;
    if (outFrames) *outFrames = obs.encodedFrames.load(std::memory_order_relaxed);
    if (outKeyframes) *outKeyframes = obs.keyframes.load(std::memory_order_relaxed);
    if (outCodecType) *outCodecType = obs.lastCodecType.load(std::memory_order_relaxed);
    if (outLastKeyBytes) *outLastKeyBytes = obs.lastKeyBytes.load(std::memory_order_relaxed);
    if (outKeyHeadHex && keyHeadHexCap > 0) {
        std::lock_guard<std::mutex> hlk(obs.headMu);
        std::snprintf(outKeyHeadHex, static_cast<size_t>(keyHeadHexCap), "%s", obs.lastKeyHeadHex);
    }
}

@end
