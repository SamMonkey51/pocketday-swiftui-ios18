import AgoraRtcKit
import CoreMedia
import CoreVideo
import TXLiteAVSDK_TRTC
import UIKit
import VolcEngineRTC

enum RTCProvider: String, Codable, Sendable {
    case volc
    case agora
    case trtc

    var badgeText: String {
        switch self {
        case .volc: return "Volc"
        case .agora: return "Agora"
        case .trtc: return "TRTC"
        }
    }
}

enum AnsLevel: Int, CaseIterable, Identifiable {
    case disable = 0
    case automatic = 4
    case low = 1
    case medium = 2
    case high = 3

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .disable: return "关闭"
        case .automatic: return "自动"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }
}

enum VoiceInputMode: String, CaseIterable, Identifiable {
    case freeTalk = "free"
    case pushToTalk = "ptt"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .freeTalk: return "自由发言"
        case .pushToTalk: return "按住说话"
        }
    }
}

enum OopzNoiseModel: String, CaseIterable, Identifiable {
    case common = "common"
    case deep = "deep"
    case extreme = "extreme"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .common: return "通用降噪"
        case .deep: return "深度降噪"
        case .extreme: return "极致 (Beta)"
        }
    }
    var summary: String {
        switch self {
        case .common: return "第一代降噪，在各种噪音环境下保持稳定自然的人声表现。"
        case .deep: return "第二代降噪，在嘈杂环境下表现更出色，更好消除键盘声。"
        case .extreme: return "第三代多噪音源 AI 降噪；若遇吞字或声音忽大忽小建议切回通用或深度。"
        }
    }
}

enum OopzAgcMode: String, CaseIterable, Identifiable {
    case off = "off"
    case weak = "weak"
    case strong = "strong"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "关闭"
        case .weak: return "标准"
        case .strong: return "增强"
        }
    }
}

enum OopzAudioQuality: Int, CaseIterable, Identifiable {
    case high64 = 64
    case ultra128 = 128
    case lossless192 = 192

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .high64: return "高 64k"
        case .ultra128: return "极高 128k"
        case .lossless192: return "无损 192k"
        }
    }
}

final class MicMeter: ObservableObject {
    @Published var levelDB: Int = -100
}

private final class AgoraWatchProxy: NSObject, AgoraRtcEngineDelegate {
    var onJoinSuccess: ((String, UInt) -> Void)?
    var onRemoteVideoState: ((UInt, AgoraVideoRemoteState, AgoraVideoRemoteReason) -> Void)?
    var onFirstRemoteVideoDecoded: ((UInt) -> Void)?
    var onFirstRemoteVideoFrame: ((UInt) -> Void)?
    var onUserJoined: ((UInt) -> Void)?
    var onUserOffline: ((UInt) -> Void)?
    var onConnectionChanged: ((AgoraConnectionState, AgoraConnectionChangedReason) -> Void)?
    var onError: ((AgoraErrorCode) -> Void)?

    func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinChannel channel: String, withUid uid: UInt, elapsed: Int) {
        onJoinSuccess?(channel, uid)
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinedOfUid uid: UInt, elapsed: Int) {
        onUserJoined?(uid)
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didOfflineOfUid uid: UInt, reason: AgoraUserOfflineReason) {
        onUserOffline?(uid)
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, remoteVideoStateChangedOfUid uid: UInt,
                   state: AgoraVideoRemoteState, reason: AgoraVideoRemoteReason, elapsed: Int) {
        onRemoteVideoState?(uid, state, reason)
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, firstRemoteVideoDecodedOfUid uid: UInt, size: CGSize, elapsed: Int) {
        onFirstRemoteVideoDecoded?(uid)
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, firstRemoteVideoFrameOfUid uid: UInt, size: CGSize, elapsed: Int) {
        onFirstRemoteVideoFrame?(uid)
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, connectionChangedTo state: AgoraConnectionState,
                   reason: AgoraConnectionChangedReason) {
        onConnectionChanged?(state, reason)
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didOccurError errorCode: AgoraErrorCode) {
        onError?(errorCode)
    }
}

private final class AgoraMainProxy: NSObject, AgoraRtcEngineDelegate {
    let token: UUID
    weak var owner: Media?

    init(token: UUID, owner: Media) {
        self.token = token
        self.owner = owner
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinChannel channel: String, withUid uid: UInt, elapsed: Int) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraDidJoin(engine: engine, token: tok, channel: channel, uid: uid)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didOccurError errorCode: AgoraErrorCode) {
        let code = errorCode.rawValue
        guard code != 0 else { return }
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraError(engine: engine, token: tok, code: code)
        }
    }

    func rtcEngineRequestToken(_ engine: AgoraRtcEngineKit) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraRequestToken(engine: engine, token: tok)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, connectionChangedTo state: AgoraConnectionState,
                   reason: AgoraConnectionChangedReason) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraConnectionChanged(engine: engine, token: tok, state: state, reason: reason)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinedOfUid uid: UInt, elapsed: Int) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraUserJoined(engine: engine, token: tok, uid: uid)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didUpdatedUserInfo userInfo: AgoraUserInfo, withUid uid: UInt) {
        let account = userInfo.userAccount ?? ""
        guard !account.isEmpty else { return }
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraUpdatedUserInfo(engine: engine, token: tok, account: account, uid: uid)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didOfflineOfUid uid: UInt, reason: AgoraUserOfflineReason) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraUserOffline(engine: engine, token: tok, uid: uid)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, remoteVideoStateChangedOfUid uid: UInt,
                   state: AgoraVideoRemoteState, reason: AgoraVideoRemoteReason, elapsed: Int) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraRemoteVideoState(engine: engine, token: tok, uid: uid, state: state)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, firstRemoteVideoDecodedOfUid uid: UInt, size: CGSize, elapsed: Int) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraFirstRemoteVideoDecoded(engine: engine, token: tok, uid: uid)
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, reportAudioVolumeIndicationOfSpeakers speakers: [AgoraRtcAudioVolumeInfo],
                   totalVolume: Int) {
        let tok = token
        let snapshot: [(uid: UInt, volume: Int, vad: Bool)] = speakers.map { ($0.uid, Int($0.volume), $0.vad != 0) }
        DispatchQueue.main.async { [weak owner] in
            owner?.handleAgoraVolumeIndication(engine: engine, token: tok, speakers: snapshot)
        }
    }
}

private final class TRTCDelegateProxy: NSObject, TRTCCloudDelegate {
    let token: UUID
    weak var owner: Media?

    init(token: UUID, owner: Media) {
        self.token = token
        self.owner = owner
    }

    func onEnterRoom(_ result: Int) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleTRTCEnterRoom(token: tok, result: result)
        }
    }

    func onError(_ errCode: TXLiteAVError, errMsg: String?, extInfo: [AnyHashable: Any]?) {
        let code = Int(errCode.rawValue)
        guard code != 0 else { return }
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleTRTCError(token: tok, code: code, errMsg: errMsg)
        }
    }

    func onExitRoom(_ reason: Int) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleTRTCExitRoom(token: tok, reason: reason)
        }
    }

    func onUserSubStreamAvailable(_ userId: String, available: Bool) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleTRTCSubStreamAvailable(token: tok, userId: userId, available: available)
        }
    }

    func onFirstVideoFrame(_ userId: String, streamType: TRTCVideoStreamType, width: Int32, height: Int32) {
        guard streamType == .sub else { return }
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleTRTCFirstVideoFrame(token: tok, userId: userId)
        }
    }

    func onRemoteUserLeaveRoom(_ userId: String, reason: Int) {
        let tok = token
        DispatchQueue.main.async { [weak owner] in
            owner?.handleTRTCRemoteUserLeave(token: tok, userId: userId)
        }
    }

    func onUserVoiceVolume(_ userVolumes: [TRTCVolumeInfo], totalVolume: Int) {
        let tok = token
        let snapshot: [(userId: String, volume: Int)] = userVolumes.map { ($0.userId ?? "", Int($0.volume)) }
        DispatchQueue.main.async { [weak owner] in
            owner?.handleTRTCVoiceVolume(token: tok, volumes: snapshot)
        }
    }
}

// All mutations and UI notifications run on the main queue. A callback queued by
// a previous room must never attach a stream to the next room's canvas.
final class Media: NSObject, ByteRTCRoomDelegate, ByteRTCEngineDelegate, AgoraAudioFrameDelegate, TRTCAudioFrameDelegate {
    private static let volcLifecycleQueue = DispatchQueue(label: "org.voicedesk.volc.lifecycle", qos: .userInitiated)
    private(set) var activeProvider: RTCProvider = .volc
    private var sessionToken = UUID()

    // VolcEngine RTC (Heybox)
    private var engine: ByteRTCEngineEx?
    private var room: ByteRTCRoomEx?
    private var volcLocalUser = ""
    private var volcUserVisible = true
    private var visibilityWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>, timer: DispatchWorkItem)] = []
    private var volcJoinWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>, timer: DispatchWorkItem)] = []
    private var voiceTracks: [String: String] = [:]
    private var screenAudio: [String: String] = [:]
    private var subscribedAudio = Set<String>()
    private let screenPublishLock = NSLock()
    private var localScreenPublished = false
    private var localScreenAudioPublished = false
    private var nextScreenPublishID: UInt64 = 0
    private var activeScreenPublishID: UInt64 = 0
    private var screenPushFailureStreak = 0
    private var screenPushErrorReported = false
    private var screenAudioPushFailureStreak = 0
    private var screenAudioPushErrorReported = false
    private var screenPushedFrameCount: UInt64 = 0
    private var screenNonBlackFrameCount: UInt64 = 0
    private var screenLastPushRC: Int32 = 0
    private var screenPublishConfirmed = false
    private var screenPublishStateLabel = "等待发布"
    private var screenSendStateLabel = "未发首帧"
    private var screenInputFPS = 0
    private var screenEncFPS = 0
    private var screenEncKbps = 0
    private var screenEncW = 0
    private var screenEncH = 0
    private var screenSentFPS = 0
    private var screenSentKbps = 0
    private var screenPublishRetryCount = 0
    private var screenPublishRetryWork: DispatchWorkItem?
    private var screenTelemetryTimer: DispatchSourceTimer?
    private var testColorBarTimer: DispatchSourceTimer?
    private var testColorBarFrameIndex: Int32 = 0
    private var lastScreenEncWidth = 0
    private var lastScreenEncHeight = 0
    private var lastScreenEncFPS = 0
    private var lastScreenEncBitrate = 0
    private var lastScreenEncKeyIntervalMs: Int32 = 0
    private var lastScreenContentCategory: Int32 = 1
    private(set) var localScreenTelemetry: String?
    private(set) var localScreenSendingActive = false
    var isVolcVisible: Bool { volcUserVisible }

    // Agora RTC (OOPZ)
    private var agoraEngine: AgoraRtcEngineKit?
    private var agoraMainProxy: AgoraMainProxy?
    private var agoraMainChannel = ""
    private var agoraLocalAccount = ""
    private var agoraUIDToAccount: [UInt: String] = [:]
    private var agoraAccountToUID: [String: UInt] = [:]
    private var agoraWatchConn: AgoraRtcConnection?
    private var agoraWatchProxy: AgoraWatchProxy?
    private var agoraWatchAnchorUID: UInt = 0
    private var agoraWatchRemoteUID: UInt = 0
    private var agoraWatchVideoReceived = false
    private var agoraWatchExJoined = false
    private var agoraMainWatchUID: UInt = 0

    // TRTC (OOPZ)
    private var trtcCloud: TRTCCloud?
    private var trtcDelegateProxy: TRTCDelegateProxy?
    private var trtcLocalUser = ""
    private var trtcActiveSubWatchUser: String?
    private var trtcSubViewStarted = false

    // Per-member playback volume (0...200, default 100)
    private(set) var userVolumes: [String: Double] = [:]
    private var canvasBoundInWindow = false

    // Unified media state
    private(set) var screens: [String: String] = [:] // stream ID -> publisher userID
    private(set) var selected: String?
    private(set) var videoStatusText: String?
    private(set) var fillScreen = false
    var sharedSound = true
    let surface = UIView()

    private var selectGeneration: UInt64 = 0
    private var firstFrameTimer: DispatchWorkItem?
    private var freezeTimer: DispatchWorkItem?
    private var pendingSubscribeWork: DispatchWorkItem?
    private var gracePublisher: String?
    private var graceTimer: DispatchWorkItem?
    private var gateCloseTimer: DispatchWorkItem?
    private var isMutedPlayback = false

    // Raw PCM mic metering for Agora & TRTC (pre-mute so voice gate never deadlocks while muted)
    private let micMeterLock = NSLock()
    private var rawMicPeakDB: Int = -100
    private var rawMicPeakLinear: Int = 0
    private var rawMicFrameCount: Int = 0
    private var lastRawMicFrameAt: CFTimeInterval = 0
    private var lastSDKLocalReportAt: CFTimeInterval = 0
    private var lastSDKLocalVAD = false

    private var voiceVolume = UserDefaults.standard.object(forKey: "voiceVolume") as? Double ?? 100
    private var shareVolume = UserDefaults.standard.object(forKey: "shareVolume") as? Double ?? 100

    private(set) var ansLevel: AnsLevel = {
        let raw = UserDefaults.standard.object(forKey: "ansLevel") as? Int ?? AnsLevel.automatic.rawValue
        return AnsLevel(rawValue: raw) ?? .automatic
    }()
    private(set) var oopzAiNoiseEnabled: Bool = UserDefaults.standard.object(forKey: "oopzAiNoiseEnabled") as? Bool ?? true
    private(set) var oopzNoiseModel: OopzNoiseModel = {
        let raw = UserDefaults.standard.string(forKey: "oopzNoiseModel") ?? OopzNoiseModel.deep.rawValue
        return OopzNoiseModel(rawValue: raw) ?? .deep
    }()
    private(set) var oopzAecEnabled: Bool = UserDefaults.standard.object(forKey: "oopzAecEnabled") as? Bool ?? true
    private(set) var oopzAgcMode: OopzAgcMode = {
        let raw = UserDefaults.standard.string(forKey: "oopzAgcMode") ?? OopzAgcMode.weak.rawValue
        return OopzAgcMode(rawValue: raw) ?? .weak
    }()
    private(set) var oopzAudioQuality: OopzAudioQuality = {
        let raw = UserDefaults.standard.object(forKey: "oopzAudioQuality") as? Int ?? OopzAudioQuality.ultra128.rawValue
        return OopzAudioQuality(rawValue: raw) ?? .ultra128
    }()
    private(set) var micGain: Double = UserDefaults.standard.object(forKey: "micGain") as? Double ?? 100
    private(set) var voiceMode: VoiceInputMode = {
        let raw = UserDefaults.standard.string(forKey: "voiceMode") ?? VoiceInputMode.freeTalk.rawValue
        return VoiceInputMode(rawValue: raw) ?? .freeTalk
    }()
    private(set) var voiceGateEnabled: Bool = UserDefaults.standard.object(forKey: "voiceGateEnabled") as? Bool ?? true
    private(set) var gateThresholdDB: Double = UserDefaults.standard.object(forKey: "gateThresholdDB") as? Double ?? -42
    private(set) var gateHoldMs: Double = UserDefaults.standard.object(forKey: "gateHoldMs") as? Double ?? 400
    private(set) var gateUseVAD: Bool = UserDefaults.standard.object(forKey: "gateUseVAD") as? Bool ?? false

    private(set) var micActive = false
    private(set) var transmitting = false
    private(set) var pttPressed = false
    private(set) var localLevelDB: Int = -100
    private(set) var localLinearVolume: Int = 0
    private(set) var localVAD = false
    private(set) var speakingUsers = Set<String>()
    let meter = MicMeter()

    var changed: () -> Void = {}
    var joined: () -> Void = {}
    var micStopped: () -> Void = {}
    var screenShareStopped: (String) -> Void = { _ in }
    var screenAudioStopped: (String) -> Void = { _ in }
    var failed: (Int, String) -> Void = { _, _ in }
    var warning: (String) -> Void = { _ in }

    func registerAlias(commonID: String, userID: String) {
        let cid = commonID.trimmingCharacters(in: .whitespacesAndNewlines)
        let uid = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty, !uid.isEmpty, let num = UInt(cid), num > 0 else { return }
        agoraUIDToAccount[num] = uid
        agoraAccountToUID[uid] = num
    }

    func resolveAgoraUID(for accountOrUID: String) -> UInt {
        let trimmed = accountOrUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let num = UInt(trimmed), num > 0 { return num }
        if let cached = agoraAccountToUID[trimmed], cached > 0 { return cached }
        if let info = agoraEngine?.getUserInfo(byUserAccount: trimmed, withError: nil), info.uid > 0 {
            agoraUIDToAccount[info.uid] = trimmed
            agoraAccountToUID[trimmed] = info.uid
            return info.uid
        }
        return 0
    }

    func isUserSpeaking(userID: String, commonID: String? = nil) -> Bool {
        if speakingUsers.contains(userID) { return true }
        if let cid = commonID, !cid.isEmpty, speakingUsers.contains(cid) { return true }
        if let mapped = agoraAccountToUID[userID], speakingUsers.contains(String(mapped)) { return true }
        return false
    }

    func userVolume(for userID: String, commonID: String? = nil) -> Double {
        if let v = userVolumes[userID] { return v }
        if let cid = commonID, !cid.isEmpty, let v = userVolumes[cid] { return v }
        return 100
    }

    func setUserVolume(userID: String, commonID: String? = nil, value: Double) {
        let clamped = min(max(value, 0), 200)
        userVolumes[userID] = clamped
        if let cid = commonID, !cid.isEmpty {
            userVolumes[cid] = clamped
        }
        applyPerUserVolume(userID: userID, commonID: commonID, volume: clamped)
        changed()
    }

    private func applyPerUserVolume(userID: String, commonID: String?, volume: Double) {
        switch activeProvider {
        case .volc:
            let scaled = Int32(min(max(voiceVolume * volume / 100.0, 0), 400))
            for (stream, pub) in voiceTracks where pub == userID {
                _ = engine?.setRemoteAudioPlaybackVolume(stream, volume: scaled)
            }
        case .agora:
            guard let agoraEngine else { return }
            let targetUID: UInt = {
                if let cid = commonID, let parsed = UInt(cid), parsed > 0 { return parsed }
                return resolveAgoraUID(for: userID)
            }()
            guard targetUID > 0 else { return }
            let vol32 = Int32(min(max(volume, 0), 400))
            _ = agoraEngine.adjustUserPlaybackSignalVolume(targetUID, volume: vol32)
            if volume <= 0 {
                _ = agoraEngine.muteRemoteAudioStream(targetUID, mute: true)
            } else if !isMutedPlayback {
                _ = agoraEngine.muteRemoteAudioStream(targetUID, mute: false)
            }
        case .trtc:
            guard let trtcCloud else { return }
            let clamped = Int32(min(max(volume, 0), 150))
            trtcCloud.setRemoteAudioVolume(userID, volume: clamped)
            if volume <= 0 {
                trtcCloud.muteRemoteAudio(userID, mute: true)
            } else if !isMutedPlayback {
                trtcCloud.muteRemoteAudio(userID, mute: false)
            }
        }
    }

    func volume(screen: Bool) -> Double { screen ? shareVolume : voiceVolume }

    func changeVolume(screen: Bool, value: Double) {
        if screen { shareVolume = value } else { voiceVolume = value }
        UserDefaults.standard.set(value, forKey: screen ? "shareVolume" : "voiceVolume")
        switch activeProvider {
        case .volc:
            for stream in subscribedAudio where (screenAudio[stream] != nil) == screen {
                applyVolume(stream)
            }
        case .agora:
            if !screen {
                if !isMutedPlayback {
                    agoraEngine?.adjustPlaybackSignalVolume(Int(min(max(voiceVolume, 0), 400)))
                }
            } else if agoraWatchExJoined, let conn = agoraWatchConn, conn.channelId != agoraMainChannel, agoraWatchRemoteUID > 0 {
                let vol = sharedSound ? Int(min(max(shareVolume, 0), 400)) : 0
                agoraEngine?.adjustUserPlaybackSignalVolumeEx(agoraWatchRemoteUID, volume: vol, connection: conn)
            }
        case .trtc:
            if !screen && !isMutedPlayback {
                trtcCloud?.setAudioPlayoutVolume(Int(min(max(voiceVolume, 0), 100)))
            }
        }
        changed()
    }

    func setAnsLevel(_ level: AnsLevel) {
        ansLevel = level
        UserDefaults.standard.set(level.rawValue, forKey: "ansLevel")
        if activeProvider == .volc, let mode = ByteRTCAnsMode(rawValue: level.rawValue) {
            _ = engine?.setAnsMode(mode)
        }
        changed()
    }

    func setOopzAiNoiseEnabled(_ enabled: Bool) {
        oopzAiNoiseEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "oopzAiNoiseEnabled")
        applyOopzAudioProcessing()
        changed()
    }

    func setOopzNoiseModel(_ model: OopzNoiseModel) {
        oopzNoiseModel = model
        UserDefaults.standard.set(model.rawValue, forKey: "oopzNoiseModel")
        applyOopzAudioProcessing()
        changed()
    }

    func setOopzAecEnabled(_ enabled: Bool) {
        oopzAecEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "oopzAecEnabled")
        applyOopzAudioProcessing()
        changed()
    }

    func setOopzAgcMode(_ mode: OopzAgcMode) {
        oopzAgcMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "oopzAgcMode")
        applyOopzAudioProcessing()
        changed()
    }

    func setOopzAudioQuality(_ quality: OopzAudioQuality) {
        oopzAudioQuality = quality
        UserDefaults.standard.set(quality.rawValue, forKey: "oopzAudioQuality")
        applyOopzAudioQuality()
        changed()
    }

    // Exact BGNS presets extracted from Oopz desktop client (app.so)
    private static let oopzBgnsCommonJSON = #"{"che.audio.bgns_config":{"bgNSpreset":1,"bgNSmode":0,"bgNSThreshold":25,"bgNSAttackTime":400,"bgNSAttackHoldTime":150,"bgNSReleaseTime":80,"bgNSReleaseHoldTime":10,"bgNSThreshold_releaselevel":18,"bgNSThreshold_releasetime":5000,"bgNSMiniThreshold":0,"bgNSThreshold_startuptime":30}}"#
    private static let oopzBgnsDeepJSON = #"{"che.audio.bgns_config":{"bgNSpreset":2,"bgNSmode":2,"bgNSThreshold":500,"bgNSAttackTime":400,"bgNSAttackHoldTime":150,"bgNSReleaseTime":20,"bgNSReleaseHoldTime":10,"bgNSThreshold_releaselevel":18,"bgNSThreshold_releasetime":8000,"bgNSMiniThreshold":200,"bgNSThreshold_startuptime":30,"bgNSnoise_detect_time":3000}}"#
    private static let oopzBgnsExtremeJSON = #"{"che.audio.bgns_config":{"bgNSpreset":3,"bgNSmode":3,"bgNSThreshold":500,"bgNSAttackTime":400,"bgNSAttackHoldTime":150,"bgNSReleaseTime":1000,"bgNSReleaseHoldTime":2,"bgNSThreshold_releaselevel":18,"bgNSThreshold_releasetime":8000,"bgNSMiniThreshold":200,"bgNSThreshold_startuptime":30,"bgNSratio_section1":2,"bgNSratio_section2":2,"bgNSratio_section3":2,"bgNSratio_section4":2,"bgNSratio_section5":2,"bgNSratio_section6":2,"bgNSratio_section7":3,"bgNSratio_section8":5,"bgNSratio_section9":5,"bgNSratio_section10":6,"bgNSratio_section11":6,"bgNSratio_section12":10,"bgNSratio_section13":15,"bgNSratio_section14":15,"bgNSratio_section15":15,"bgNSratio_section16":15,"bgNSratio_section17":15,"bgNSratio_section18":60,"bgNSnoise_detect_time":200,"bgns_ns_estimate_low_freq":1500,"bgns_ns_estimate_high_freq":8000}}"#

    private func applyOopzAudioProcessing() {
        switch activeProvider {
        case .agora:
            applyAgoraOopzAudioProcessing()
        case .trtc:
            applyTRTCOopzAudioProcessing()
        case .volc:
            break
        }
    }

    private func applyOopzAudioQuality() {
        switch activeProvider {
        case .agora:
            guard let agoraEngine else { return }
            switch oopzAudioQuality {
            case .high64:
                agoraEngine.setAudioProfile(.musicStandard)
                agoraEngine.setParameters(#"{"che.audio.custom_channel_num":1,"che.audio.custom_bitrate":64000}"#)
                agoraEngine.setParameters(#"{"che.audio.music_high_quality":false}"#)
            case .ultra128:
                agoraEngine.setAudioProfile(.musicHighQuality)
                agoraEngine.setParameters(#"{"che.audio.custom_channel_num":1,"che.audio.custom_bitrate":128000}"#)
                agoraEngine.setParameters(#"{"che.audio.music_high_quality":true}"#)
            case .lossless192:
                agoraEngine.setAudioProfile(.musicHighQualityStereo)
                agoraEngine.setParameters(#"{"che.audio.custom_channel_num":2,"che.audio.custom_bitrate":192000}"#)
                agoraEngine.setParameters(#"{"che.audio.music_high_quality":true}"#)
            }
        case .trtc:
            guard let trtcCloud, micActive else { return }
            let quality: TRTCAudioQuality = (oopzAudioQuality == .high64) ? .default : .music
            trtcCloud.startLocalAudio(quality)
        case .volc:
            break
        }
    }

    private func applyAgoraOopzAudioProcessing() {
        guard let agoraEngine else { return }
        // Oopz desktop low-latency & packet-loss resilience defaults
        agoraEngine.setParameters(#"{"che.audio.rsfec":true}"#)
        agoraEngine.setParameters(#"{"che.audio.max_target_delay":100}"#)
        agoraEngine.setParameters(#"{"che.audio.only_report_micvolume":true}"#)
        agoraEngine.setParameters(#"{"che.audio.mute_microphone_only":true}"#)

        // 1. AI Noise Suppression (3-generation Oopz models + BGNS presets)
        if oopzAiNoiseEnabled {
            let rawMode: Int = (oopzNoiseModel == .extreme) ? 1 : 0
            if let ainsMode = AUDIO_AINS_MODE(rawValue: rawMode) {
                agoraEngine.setAINSMode(true, mode: ainsMode)
            }
            agoraEngine.setParameters(#"{"che.audio.ans.enable":true}"#)
            agoraEngine.setParameters(#"{"che.audio.sf.enabled":true}"#)
            switch oopzNoiseModel {
            case .common:
                agoraEngine.setParameters(#"{"che.audio.sf.ainsModelPref":0}"#)
                agoraEngine.setParameters(Self.oopzBgnsCommonJSON)
            case .deep:
                agoraEngine.setParameters(#"{"che.audio.sf.ainsModelPref":10}"#)
                agoraEngine.setParameters(#"{"che.audio.sf.nsngAlgRoute":12}"#)
                agoraEngine.setParameters(Self.oopzBgnsDeepJSON)
            case .extreme:
                agoraEngine.setParameters(#"{"che.audio.sf.ainsModelPref":10}"#)
                agoraEngine.setParameters(#"{"che.audio.sf.nsngAlgRoute":12}"#)
                agoraEngine.setParameters(Self.oopzBgnsExtremeJSON)
            }
        } else {
            if let ainsMode = AUDIO_AINS_MODE(rawValue: 0) {
                agoraEngine.setAINSMode(false, mode: ainsMode)
            }
            agoraEngine.setParameters(#"{"che.audio.sf.enabled":false}"#)
            agoraEngine.setParameters(#"{"che.audio.ans.enable":false}"#)
        }

        // 2. Echo Cancellation (AEC)
        agoraEngine.setParameters("{\"che.audio.aec.enable\":\(oopzAecEnabled ? "true" : "false")}")
        if oopzAecEnabled {
            agoraEngine.setParameters(#"{"che.audio.aec.split_srate_for_48k":16000}"#)
        }

        // 3. Automatic Gain Control (AGC — off / weak / strong per agora_agc_only.dart)
        switch oopzAgcMode {
        case .off:
            agoraEngine.setParameters(#"{"che.audio.agc.enable":false}"#)
        case .weak:
            agoraEngine.setParameters(#"{"che.audio.agc.enable":true}"#)
            agoraEngine.setParameters(#"{"che.audio.agc.mode":1}"#)
            agoraEngine.setParameters(#"{"che.audio.agc.compressionGain":6}"#)
            agoraEngine.setParameters(#"{"che.audio.agc.compressionMaxGain":9}"#)
        case .strong:
            agoraEngine.setParameters(#"{"che.audio.agc.enable":true}"#)
            agoraEngine.setParameters(#"{"che.audio.agc.mode":1}"#)
            agoraEngine.setParameters(#"{"che.audio.agc.compressionGain":12}"#)
            agoraEngine.setParameters(#"{"che.audio.agc.compressionMaxGain":18}"#)
        }
    }

    private func applyTRTCOopzAudioProcessing() {
        guard let trtcCloud else { return }
        trtcCloud.callExperimentalAPI(#"{"api":"setLowLatencyModeEnabled","params":{"enable":true}}"#)

        // 1. TRTC ANS + Tianlai AI Noise Suppression (level 120 = AINS, style 0/1/2)
        if oopzAiNoiseEnabled {
            let level: Int
            let style: Int
            switch oopzNoiseModel {
            case .common:
                level = 100
                style = 0
            case .deep:
                level = 120
                style = 1
            case .extreme:
                level = 120
                style = 2
            }
            trtcCloud.callExperimentalAPI("{\"api\":\"enableAudioANS\",\"params\":{\"enable\":1,\"level\":\(level)}}")
            trtcCloud.callExperimentalAPI("{\"api\":\"setAudioAINSStyle\",\"params\":{\"style\":\(style)}}")
        } else {
            trtcCloud.callExperimentalAPI(#"{"api":"enableAudioANS","params":{"enable":0,"level":0}}"#)
        }

        // 2. TRTC AEC
        trtcCloud.callExperimentalAPI("{\"api\":\"enableAudioAEC\",\"params\":{\"enable\":\(oopzAecEnabled ? 1 : 0),\"level\":\(oopzAecEnabled ? 100 : 0)}}")

        // 3. TRTC AGC
        let agcEnable = (oopzAgcMode != .off) ? 1 : 0
        let agcLevel = (oopzAgcMode == .strong) ? 100 : ((oopzAgcMode == .weak) ? 60 : 0)
        trtcCloud.callExperimentalAPI("{\"api\":\"enableAudioAGC\",\"params\":{\"enable\":\(agcEnable),\"level\":\(agcLevel)}}")
    }

    func setMicGain(_ value: Double) {
        let clamped = min(max(value, 0), 200)
        micGain = clamped
        UserDefaults.standard.set(clamped, forKey: "micGain")
        switch activeProvider {
        case .volc:
            _ = engine?.setCaptureVolume(Int32(clamped))
        case .agora:
            agoraEngine?.adjustRecordingSignalVolume(Int(clamped))
        case .trtc:
            trtcCloud?.setAudioCaptureVolume(Int(min(clamped, 100)))
        }
        changed()
    }

    func setVoiceMode(_ mode: VoiceInputMode) {
        guard voiceMode != mode else { return }
        voiceMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "voiceMode")
        gateCloseTimer?.cancel()
        gateCloseTimer = nil
        pttPressed = false
        if micActive {
            switch mode {
            case .pushToTalk:
                setTransmitting(false)
            case .freeTalk:
                setTransmitting(!voiceGateEnabled)
            }
        }
        changed()
    }

    func setVoiceGateEnabled(_ enabled: Bool) {
        voiceGateEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "voiceGateEnabled")
        gateCloseTimer?.cancel()
        gateCloseTimer = nil
        if micActive && voiceMode == .freeTalk {
            if !enabled {
                setTransmitting(true)
            } else {
                let open = localLevelDB >= Int(gateThresholdDB) && (!gateUseVAD || localVAD)
                setTransmitting(open)
            }
        }
        changed()
    }

    func setGateThresholdDB(_ db: Double) {
        let clamped = min(max(db, -70), -15)
        gateThresholdDB = clamped
        UserDefaults.standard.set(clamped, forKey: "gateThresholdDB")
        changed()
    }

    func setGateHoldMs(_ ms: Double) {
        let clamped = min(max(ms, 150), 1000)
        gateHoldMs = clamped
        UserDefaults.standard.set(clamped, forKey: "gateHoldMs")
        changed()
    }

    func setGateUseVAD(_ enabled: Bool) {
        gateUseVAD = enabled
        UserDefaults.standard.set(enabled, forKey: "gateUseVAD")
        changed()
    }

    func setPTTPressed(_ pressed: Bool) {
        guard micActive, voiceMode == .pushToTalk else { return }
        guard pttPressed != pressed else { return }
        pttPressed = pressed
        setTransmitting(pressed)
        changed()
    }

    private func setTransmitting(_ enabled: Bool) {
        guard transmitting != enabled else { return }
        switch activeProvider {
        case .volc:
            guard let room else { return }
            if room.publishStreamAudio(enabled) == 0 {
                transmitting = enabled
            }
        case .agora:
            guard let agoraEngine else { return }
            _ = agoraEngine.muteLocalAudioStream(!enabled)
            transmitting = enabled
        case .trtc:
            guard let trtcCloud else { return }
            trtcCloud.muteLocalAudio(!enabled)
            transmitting = enabled
        }
    }

    private func setLocalLevel(_ db: Int, linear: Int, vad: Bool) {
        localLevelDB = db
        localLinearVolume = linear
        localVAD = vad
        if meter.levelDB != db {
            meter.levelDB = db
        }
    }

    private func updateLocalGate(clampedDB: Int, linear: Int, vad: Bool) {
        guard micActive else {
            if localLevelDB != -100 || localLinearVolume != 0 {
                setLocalLevel(-100, linear: 0, vad: false)
            }
            return
        }
        setLocalLevel(clampedDB, linear: linear, vad: vad)

        let wasTransmitting = transmitting
        if voiceMode == .freeTalk && voiceGateEnabled {
            let triggered = clampedDB >= Int(gateThresholdDB) && (!gateUseVAD || vad)
            if triggered {
                gateCloseTimer?.cancel()
                gateCloseTimer = nil
                if !transmitting {
                    setTransmitting(true)
                }
            } else if transmitting && gateCloseTimer == nil {
                let hold = gateHoldMs / 1000.0
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.gateCloseTimer = nil
                    guard self.micActive, self.voiceMode == .freeTalk, self.voiceGateEnabled else { return }
                    self.setTransmitting(false)
                    self.changed()
                }
                gateCloseTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + hold, execute: work)
            }
        }
        if transmitting != wasTransmitting {
            changed()
        }
    }

    private func applyVolume(_ stream: String) {
        if screenAudio[stream] != nil {
            _ = engine?.setRemoteAudioPlaybackVolume(stream, volume: Int32(shareVolume))
            return
        }
        let pub = voiceTracks[stream]
        let userScale = pub.flatMap { userVolumes[$0] } ?? 100
        let level = min(max(voiceVolume * userScale / 100.0, 0), 400)
        _ = engine?.setRemoteAudioPlaybackVolume(stream, volume: Int32(level))
    }

    // MARK: - Connect / Disconnect

    func connect(_ c: Credentials, invisible: Bool) throws {
        if engine != nil || room != nil || agoraEngine != nil || trtcCloud != nil {
            disconnect()
        }
        sessionToken = UUID()
        isMutedPlayback = false
        surface.backgroundColor = .black

        let provider = c.rtcProvider
        activeProvider = provider

        switch provider {
        case .volc:
            try connectVolc(c, invisible: invisible)
        case .agora:
            try connectAgora(c)
        case .trtc:
            try connectTRTC(c)
        }
    }

    private func connectVolc(_ c: Credentials, invisible: Bool) throws {
        // Ensure any in-flight async Volc teardown on volcLifecycleQueue finishes before constructing a new engine.
        Self.volcLifecycleQueue.sync {}
        let config = ByteRTCEngineConfig()
        config.appID = c.app_id
        config.parameters = [:]
        // Use createRTCEngineExMulti/destroyRTCEngineExMulti to bypass a VolcEngineRTC 3.60.108
        // iOS SDK bug where createRTCEngineEx (isMulti=NO) constructs plain IRTCEngine instead
        // of IRTCEngineEx and causes destroyRTCEngineEx to leak the C++ engine / UAF on leave.
        let created = ByteRTCEngineEx.createRTCEngineExMulti(config, delegate: self) as? ByteRTCEngineEx
        engine = created
        guard let engine = created, let target = engine.createRTCRoomEx(c.channel_id) else {
            if let old = created { ByteRTCEngineEx.destroyMulti(old) }
            engine = nil
            throw VoiceError("无法创建 RTC 房间")
        }
        if let mode = ByteRTCAnsMode(rawValue: ansLevel.rawValue) {
            _ = engine.setAnsMode(mode)
        }
        _ = engine.setCaptureVolume(Int32(micGain))

        // Configure external screen audio source for ReplayKit screen sharing (verified in VolcEngineRTC binary).
        if engine.responds(to: NSSelectorFromString("setScreenAudioSourceType:")) {
            _ = engine.setScreenAudioSourceType(.external)
        }

        let propConfig = ByteRTCAudioPropertiesConfig()
        propConfig.interval = 100
        propConfig.enableVad = true
        propConfig.enableSpectrum = false
        propConfig.smooth = 0.35
        propConfig.localMainReportMode = .normal
        _ = engine.enableAudioPropertiesReport(propConfig)

        room = target
        volcLocalUser = c.user_id
        volcUserVisible = !invisible
        target.delegate = self
        let user = ByteRTCUserInfo()
        user.userId = c.user_id
        let settings = ByteRTCRoomConfig()
        settings.isPublishAudio = false
        settings.isPublishVideo = false
        settings.isAutoSubscribeAudio = false
        settings.isAutoSubscribeVideo = false
        let status = target.joinRoom(c.token, userInfo: user, userVisibility: !invisible, roomConfig: settings)
        guard status == 0 else {
            target.delegate = nil
            target.destroy()
            room = nil
            ByteRTCEngineEx.destroyMulti(engine)
            self.engine = nil
            throw VoiceError("RTC 入房失败（\(status)）")
        }
    }

    private func connectAgora(_ c: Credentials) throws {
        let config = AgoraRtcEngineConfig()
        config.appId = c.app_id
        config.channelProfile = .liveBroadcasting
        config.audioScenario = .gameStreaming
        let proxy = AgoraMainProxy(token: sessionToken, owner: self)
        let kit = AgoraRtcEngineKit.sharedEngine(with: config, delegate: proxy)
        kit.delegate = proxy
        agoraMainProxy = proxy
        agoraEngine = kit
        agoraMainChannel = c.channel_id
        agoraLocalAccount = c.user_id

        kit.enableAudio()
        kit.setRecordingAudioFrameParametersWithSampleRate(48000, channel: 1, mode: .readOnly, samplesPerCall: 960)
        kit.setChannelProfile(.liveBroadcasting)
        kit.setClientRole(.broadcaster)
        kit.setAudioScenario(.gameStreaming)
        applyOopzAudioQuality()
        applyAgoraOopzAudioProcessing()
        kit.enableAudioVolumeIndication(200, smooth: 3, reportVad: true)
        kit.muteLocalAudioStream(true)
        kit.enableLocalAudio(false)
        kit.adjustRecordingSignalVolume(Int(micGain))
        kit.adjustPlaybackSignalVolume(Int(min(max(voiceVolume, 0), 400)))

        let opts = AgoraRtcChannelMediaOptions()
        opts.channelProfile = .liveBroadcasting
        opts.clientRoleType = .broadcaster
        opts.autoSubscribeAudio = true
        opts.autoSubscribeVideo = true
        opts.publishMicrophoneTrack = false
        opts.publishCameraTrack = false

        let rc: Int32
        if let numericUID = UInt(c.user_id), numericUID > 0 {
            rc = kit.joinChannel(byToken: c.token, channelId: c.channel_id, uid: numericUID, mediaOptions: opts, joinSuccess: nil)
        } else {
            rc = kit.joinChannel(byToken: c.token, channelId: c.channel_id, userAccount: c.user_id, mediaOptions: opts, joinSuccess: nil)
        }
        guard rc == 0 else {
            kit.delegate = nil
            agoraMainProxy = nil
            AgoraRtcEngineKit.destroy()
            agoraEngine = nil
            throw VoiceError("Oopz Agora 入房失败（\(rc)）")
        }
    }

    private func connectTRTC(_ c: Credentials) throws {
        guard let sdkAppID = UInt32(c.app_id), sdkAppID > 0 else {
            throw VoiceError("Oopz TRTC AppID 无效")
        }
        let cloud = TRTCCloud.sharedInstance()
        let proxy = TRTCDelegateProxy(token: sessionToken, owner: self)
        trtcDelegateProxy = proxy
        trtcCloud = cloud
        trtcLocalUser = c.user_id
        cloud.addDelegate(proxy)

        let params = TRTCParams()
        params.sdkAppId = sdkAppID
        params.userId = c.user_id
        params.userSig = c.token
        params.role = .anchor
        if let numRoom = UInt32(c.channel_id), numRoom > 0, String(numRoom) == c.channel_id {
            params.roomId = numRoom
        } else {
            params.roomId = 0
            params.strRoomId = c.channel_id
        }

        cloud.enableAudioVolumeEvaluation(200)
        cloud.muteLocalAudio(true)
        cloud.setAudioCaptureVolume(Int(min(micGain, 100)))
        cloud.setAudioPlayoutVolume(Int(min(voiceVolume, 100)))
        applyTRTCOopzAudioProcessing()
        cloud.enterRoom(params, appScene: .audioCall)
    }

    func becomeVisible() throws {
        if activeProvider == .volc {
            guard room?.setUserVisibility(true) == 0 else { throw VoiceError("频道未允许切换到发言状态") }
        }
    }

    @discardableResult
    func updateVolcToken(_ token: String) -> Int32 {
        guard activeProvider == .volc, let room, !token.isEmpty else { return -201 }
        return room.updateToken(token)
    }

    @MainActor
    func becomeVisibleAsync() async throws {
        guard activeProvider == .volc else { return }
        guard let targetRoom = room else { throw VoiceError("语音已断开") }
        if volcUserVisible { return }
        let rc = targetRoom.setUserVisibility(true)
        guard rc == 0 else { throw VoiceError("频道未允许切换到发言状态（RTC \(rc)）") }
        let waiterID = UUID()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let timer = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if let idx = self.visibilityWaiters.firstIndex(where: { $0.id == waiterID }) {
                    let entry = self.visibilityWaiters.remove(at: idx)
                    entry.cont.resume(throwing: VoiceError("等待频道可见状态确认超时"))
                }
            }
            self.visibilityWaiters.append((id: waiterID, cont: cont, timer: timer))
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: timer)
        }
    }

    @MainActor
    func reconnectVolcVisibly(_ c: Credentials) async throws {
        await disconnectAsync()
        sessionToken = UUID()
        isMutedPlayback = false
        surface.backgroundColor = .black
        activeProvider = .volc
        try connectVolc(c, invisible: false)
        let waiterID = UUID()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let timer = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if let idx = self.volcJoinWaiters.firstIndex(where: { $0.id == waiterID }) {
                    let entry = self.volcJoinWaiters.remove(at: idx)
                    entry.cont.resume(throwing: VoiceError("可见模式重连 RTC 超时"))
                }
            }
            self.volcJoinWaiters.append((id: waiterID, cont: cont, timer: timer))
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: timer)
        }
    }

    private func resolveVisibilityWaiters(result: Result<Void, Error>) {
        guard !visibilityWaiters.isEmpty else { return }
        let pending = visibilityWaiters
        visibilityWaiters.removeAll()
        for entry in pending {
            entry.timer.cancel()
            switch result {
            case .success:
                entry.cont.resume()
            case .failure(let err):
                entry.cont.resume(throwing: err)
            }
        }
    }

    private func resolveVolcJoinWaiters(result: Result<Void, Error>) {
        guard !volcJoinWaiters.isEmpty else { return }
        let pending = volcJoinWaiters
        volcJoinWaiters.removeAll()
        for entry in pending {
            entry.timer.cancel()
            switch result {
            case .success:
                entry.cont.resume()
            case .failure(let err):
                entry.cont.resume(throwing: err)
            }
        }
    }

    // MARK: - Heybox Local Screen Share Publishing (VolcEngineRTC Ex Screen Stream)

    func pushedScreenFrameCount(for publishID: UInt64) -> UInt64 {
        screenPublishLock.lock()
        defer { screenPublishLock.unlock() }
        guard localScreenPublished, activeScreenPublishID == publishID else { return 0 }
        return screenPushedFrameCount
    }

    private func rebuildScreenTelemetryLocked() -> (text: String, sending: Bool) {
        let pushed = screenPushedFrameCount
        let nonBlack = screenNonBlackFrameCount
        let lastRC = screenLastPushRC
        let pubLabel = screenPublishStateLabel
        let sendLabel = screenSendStateLabel
        let encW = screenEncW
        let encH = screenEncH
        let encFPS = screenEncFPS
        let encKbps = screenEncKbps
        let sentFPS = screenSentFPS
        let sentKbps = screenSentKbps

        var obsEncFrames: UInt64 = 0
        var obsKeyframes: UInt64 = 0
        var obsCodecType: Int32 = 0
        var obsLastKeyBytes: Int32 = 0
        VDVolcExGetLocalEncodedStats(&obsEncFrames, &obsKeyframes, &obsCodecType, &obsLastKeyBytes)
        let codecName: String = {
            switch obsCodecType {
            case 1: return "H264"
            case 2: return "VC1"
            default: return obsCodecType > 0 ? "C\(obsCodecType)" : ""
            }
        }()
        let idrPart: String = {
            if obsEncFrames == 0 && obsKeyframes == 0 { return "" }
            let kb = obsLastKeyBytes > 0 ? " \(obsLastKeyBytes / 1024)KB" : ""
            let cn = codecName.isEmpty ? "" : " \(codecName)"
            return " · I:\(obsKeyframes)/\(obsEncFrames)\(cn)\(kb)"
        }()

        let pushPart: String = (lastRC != 0)
            ? "推:\(pushed)(错\(lastRC))"
            : "推:\(pushed)(亮\(nonBlack))"
        let encDim = (encW > 0 && encH > 0) ? "\(encW)×\(encH) " : ""
        let encPart = "编:\(encDim)\(encFPS)f \(encKbps)k"
        let sentPart = "发:\(sentFPS)f \(sentKbps)k"
        let statePart = (sendLabel != "未发首帧") ? sendLabel : pubLabel
        let text = "\(pushPart) · \(encPart)\(idrPart) · \(sentPart) · \(statePart)"
        let sending = (sentKbps > 0 || sentFPS > 0 || sendLabel == "已发首帧")
        return (text, sending)
    }

    private func refreshScreenTelemetryOnMain() {
        screenPublishLock.lock()
        let active = localScreenPublished
        let result = active ? rebuildScreenTelemetryLocked() : nil
        screenPublishLock.unlock()
        guard let result else { return }
        if localScreenTelemetry != result.text || localScreenSendingActive != result.sending {
            localScreenTelemetry = result.text
            localScreenSendingActive = result.sending
            changed()
        }
    }

    private func startScreenTelemetryTimer() {
        stopScreenTelemetryTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(800), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.refreshScreenTelemetryOnMain()
        }
        screenTelemetryTimer = timer
        timer.resume()
    }

    private func stopScreenTelemetryTimer() {
        screenTelemetryTimer?.cancel()
        screenTelemetryTimer = nil
    }

    func startHeyboxScreenPublish(quality: HeyboxShareQuality,
                                  includeAudio: Bool,
                                  keyFrameIntervalMs: Int32 = 0,
                                  contentCategory: Int32 = 1) throws -> (publishID: UInt64, audioEnabled: Bool) {
        guard activeProvider == .volc, let engine, let room else {
            throw VoiceError("仅黑盒语音频道支持本地屏幕共享")
        }
        guard room.responds(to: NSSelectorFromString("publishStream:mediaStreamType:")) else {
            throw VoiceError("当前 VolcEngineRTC 运行时不支持屏幕共享推流")
        }

        screenPublishRetryWork?.cancel()
        screenPublishRetryWork = nil
        stopTestColorBarsInternal()
        VDVolcExResetScreenVideoState()
        _ = VDVolcExSetLocalEncodedObserver(engine, 1)

        // Configure kStreamIndexScreen external video source via C++ IRTCEngineEx before pushing frames;
        // without this, VolcEngineRTC keeps the screen stream on internal capture and drops pushed frames (-3).
        var audioRC: Int32 = 0
        let srcRC = VDVolcExConfigureScreenExternal(engine, contentCategory, &audioRC)
        guard srcRC == 0 else {
            _ = VDVolcExSetLocalEncodedObserver(engine, 0)
            throw VoiceError("配置黑盒外部共享视频源失败（RTC \(srcRC)）")
        }
        let effectiveIncludeAudio = includeAudio && (audioRC == 0)
        if includeAudio && audioRC != 0 {
            warning("共享音频源初始化失败（RTC \(audioRC)），本次仅共享画面")
        }

        let encRC = VDVolcExSetScreenEncoderConfig(
            engine,
            Int32(quality.shortEdge),
            Int32(quality.longEdge),
            Int32(quality.fps),
            Int32(quality.maxBitrateKbps),
            keyFrameIntervalMs
        )
        guard encRC == 0 else {
            _ = VDVolcExSetLocalEncodedObserver(engine, 0)
            throw VoiceError("配置共享视频编码失败（RTC \(encRC)）")
        }

        let mediaType: ByteRTCMediaStreamType = effectiveIncludeAudio ? .both : .video
        screenPublishLock.lock()
        nextScreenPublishID &+= 1
        if nextScreenPublishID == 0 { nextScreenPublishID = 1 }
        let pubID = nextScreenPublishID
        activeScreenPublishID = pubID
        localScreenPublished = true
        localScreenAudioPublished = effectiveIncludeAudio
        screenPushFailureStreak = 0
        screenPushErrorReported = false
        screenAudioPushFailureStreak = 0
        screenAudioPushErrorReported = false
        screenPushedFrameCount = 0
        screenNonBlackFrameCount = 0
        screenLastPushRC = 0
        screenPublishConfirmed = false
        screenPublishStateLabel = "等待发布"
        screenSendStateLabel = "未发首帧"
        screenInputFPS = 0
        screenEncFPS = 0
        screenEncKbps = 0
        screenEncW = 0
        screenEncH = 0
        screenSentFPS = 0
        screenSentKbps = 0
        screenPublishRetryCount = 0
        lastScreenEncWidth = quality.shortEdge
        lastScreenEncHeight = quality.longEdge
        lastScreenEncFPS = quality.fps
        lastScreenEncBitrate = quality.maxBitrateKbps
        lastScreenEncKeyIntervalMs = keyFrameIntervalMs
        lastScreenContentCategory = contentCategory
        let initialTelemetry = rebuildScreenTelemetryLocked()
        screenPublishLock.unlock()

        let pubRC = room.publishStream(.indexScreen, mediaStreamType: mediaType)
        guard pubRC == 0 else {
            screenPublishLock.lock()
            if activeScreenPublishID == pubID {
                localScreenPublished = false
                localScreenAudioPublished = false
                activeScreenPublishID = 0
            }
            screenPublishLock.unlock()
            _ = VDVolcExSetLocalEncodedObserver(engine, 0)
            throw VoiceError("发布黑盒屏幕共享流失败（RTC \(pubRC)）")
        }

        localScreenTelemetry = initialTelemetry.text
        localScreenSendingActive = initialTelemetry.sending
        startScreenTelemetryTimer()
        changed()
        return (pubID, effectiveIncludeAudio)
    }

    func startTestColorBars(quality: HeyboxShareQuality, publishID: UInt64) {
        stopTestColorBarsInternal()
        let targetW = Int32(quality.longEdge)
        let targetH = Int32(quality.shortEdge)
        let fps = max(15, min(quality.fps, 30))
        testColorBarFrameIndex = 0

        screenPublishLock.lock()
        if localScreenPublished && activeScreenPublishID == publishID, let activeEngine = engine {
            if lastScreenEncWidth != Int(targetW) || lastScreenEncHeight != Int(targetH) || lastScreenEncFPS != fps {
                if VDVolcExSetScreenEncoderConfig(activeEngine, targetW, targetH, Int32(fps), Int32(quality.maxBitrateKbps), lastScreenEncKeyIntervalMs) == 0 {
                    lastScreenEncWidth = Int(targetW)
                    lastScreenEncHeight = Int(targetH)
                    lastScreenEncFPS = fps
                    lastScreenEncBitrate = quality.maxBitrateKbps
                }
            }
        }
        screenPublishLock.unlock()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(1000 / fps))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.screenPublishLock.lock()
            guard self.localScreenPublished,
                  self.activeScreenPublishID == publishID,
                  self.activeProvider == .volc,
                  let activeEngine = self.engine else {
                self.screenPublishLock.unlock()
                return
            }
            let idx = self.testColorBarFrameIndex
            self.testColorBarFrameIndex &+= 1
            let rc = VDVolcExPushTestColorBarFrame(activeEngine, targetW, targetH, idx)
            self.screenLastPushRC = rc
            if rc == 0 {
                self.screenPushFailureStreak = 0
                self.screenPushedFrameCount &+= 1
                self.screenNonBlackFrameCount &+= 1
            }
            self.screenPublishLock.unlock()
        }
        testColorBarTimer = timer
        timer.resume()
    }

    private func stopTestColorBarsInternal() {
        testColorBarTimer?.cancel()
        testColorBarTimer = nil
    }

    @discardableResult
    func updateHeyboxScreenAudioPublish(_ includeAudio: Bool) -> Bool {
        guard activeProvider == .volc, let room else { return false }
        screenPublishLock.lock()
        let active = localScreenPublished
        let prevAudio = localScreenAudioPublished
        screenPublishLock.unlock()
        guard active else { return false }
        guard prevAudio != includeAudio else { return true }

        if includeAudio, let engine, engine.responds(to: NSSelectorFromString("setScreenAudioSourceType:")) {
            _ = engine.setScreenAudioSourceType(.external)
        }
        let sel = includeAudio ? "publishStream:mediaStreamType:" : "unpublishStream:mediaStreamType:"
        guard room.responds(to: NSSelectorFromString(sel)) else { return false }
        let rc: Int32 = includeAudio
            ? room.publishStream(.indexScreen, mediaStreamType: .audio)
            : room.unpublishStream(.indexScreen, mediaStreamType: .audio)
        if rc == 0 {
            screenPublishLock.lock()
            localScreenAudioPublished = includeAudio
            screenAudioPushFailureStreak = 0
            screenAudioPushErrorReported = false
            screenPublishLock.unlock()
            return true
        }
        return false
    }

    func stopHeyboxScreenPublish() {
        screenPublishRetryWork?.cancel()
        screenPublishRetryWork = nil
        stopTestColorBarsInternal()
        stopScreenTelemetryTimer()
        screenPublishLock.lock()
        let wasPublished = localScreenPublished || localScreenAudioPublished
        localScreenPublished = false
        localScreenAudioPublished = false
        // Only clear activeScreenPublishID; keep nextScreenPublishID strictly monotonic so prior callbacks never match.
        activeScreenPublishID = 0
        screenPushFailureStreak = 0
        screenPushErrorReported = false
        screenAudioPushFailureStreak = 0
        screenAudioPushErrorReported = false
        screenPushedFrameCount = 0
        screenNonBlackFrameCount = 0
        screenLastPushRC = 0
        screenPublishConfirmed = false
        screenPublishStateLabel = "等待发布"
        screenSendStateLabel = "未发首帧"
        screenInputFPS = 0
        screenEncFPS = 0
        screenEncKbps = 0
        screenEncW = 0
        screenEncH = 0
        screenSentFPS = 0
        screenSentKbps = 0
        screenPublishRetryCount = 0
        lastScreenEncWidth = 0
        lastScreenEncHeight = 0
        lastScreenEncFPS = 0
        lastScreenEncBitrate = 0
        lastScreenEncKeyIntervalMs = 0
        lastScreenContentCategory = 1
        let activeRoom = room
        let activeEngine = engine
        screenPublishLock.unlock()
        if let activeEngine {
            _ = VDVolcExSetLocalEncodedObserver(activeEngine, 0)
        }
        VDVolcExResetScreenVideoState()
        if localScreenTelemetry != nil || localScreenSendingActive {
            localScreenTelemetry = nil
            localScreenSendingActive = false
            changed()
        }

        if wasPublished, activeProvider == .volc, let activeRoom,
           activeRoom.responds(to: NSSelectorFromString("unpublishStream:mediaStreamType:")) {
            // Explicitly unpublish both video and audio on .indexScreen so no audio track can linger.
            _ = activeRoom.unpublishStream(.indexScreen, mediaStreamType: .both)
        }
    }

    private func resendLastScreenFrameAsync(expectedPublishID: UInt64) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.screenPublishLock.lock()
            guard self.localScreenPublished,
                  self.activeScreenPublishID == expectedPublishID,
                  self.activeProvider == .volc,
                  let activeEngine = self.engine else {
                self.screenPublishLock.unlock()
                return
            }
            _ = VDVolcExResendLastScreenVideoFrame(activeEngine)
            self.screenPublishLock.unlock()
        }
    }

    func pushExternalScreenVideoFrame(_ pixelBuffer: CVPixelBuffer, timestamp: CMTime,
                                      quality: HeyboxShareQuality, rotationDegrees: UInt16 = 0,
                                      publishID: UInt64) {
        guard publishID != 0 else { return }
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW >= 2, srcH >= 2 else { return }

        let dispW = (rotationDegrees == 90 || rotationDegrees == 270) ? srcH : srcW
        let dispH = (rotationDegrees == 90 || rotationDegrees == 270) ? srcW : srcH
        let target = BroadcastOrientation.scaledEvenDimensions(
            width: dispW,
            height: dispH,
            maxLongEdge: quality.longEdge,
            maxShortEdge: quality.shortEdge
        )

        var reportFailureRC: Int32?
        screenPublishLock.lock()
        guard localScreenPublished, activeScreenPublishID == publishID, activeProvider == .volc, let activeEngine = engine else {
            screenPublishLock.unlock()
            return
        }
        let needsEncoderUpdate = (lastScreenEncWidth != target.width ||
                                  lastScreenEncHeight != target.height ||
                                  lastScreenEncFPS != quality.fps ||
                                  lastScreenEncBitrate != quality.maxBitrateKbps)
        if needsEncoderUpdate {
            // Only commit cached dimensions when SDK accepts reconfiguration so failures retry cleanly.
            let encRC = VDVolcExSetScreenEncoderConfig(
                activeEngine,
                Int32(target.width),
                Int32(target.height),
                Int32(quality.fps),
                Int32(quality.maxBitrateKbps),
                lastScreenEncKeyIntervalMs
            )
            if encRC == 0 {
                lastScreenEncWidth = target.width
                lastScreenEncHeight = target.height
                lastScreenEncFPS = quality.fps
                lastScreenEncBitrate = quality.maxBitrateKbps
            }
        }

        let rot: Int32
        switch rotationDegrees {
        case 90, 180, 270: rot = Int32(rotationDegrees)
        default: rot = 0
        }
        var nonBlack: Int32 = 0
        let pushRC = VDVolcExPushScreenVideoFrame(activeEngine, pixelBuffer, timestamp, rot, &nonBlack)
        screenLastPushRC = pushRC
        if pushRC == 0 {
            screenPushFailureStreak = 0
            screenPushedFrameCount &+= 1
            if nonBlack != 0 {
                screenNonBlackFrameCount &+= 1
            }
        } else {
            screenPushFailureStreak += 1
            if screenPushFailureStreak >= 5 && !screenPushErrorReported {
                screenPushErrorReported = true
                reportFailureRC = pushRC
            }
        }
        screenPublishLock.unlock()

        if let rc = reportFailureRC {
            DispatchQueue.main.async { [weak self] in
                self?.warning("黑盒屏幕共享推帧异常（RTC \(rc)）")
            }
        }
    }

    func pushExternalScreenAudioFrame(_ pcmData: Data, publishID: UInt64) {
        guard publishID != 0, pcmData.count == 480 * 2 * 2 else { return }
        var reportAudioRC: Int32?
        screenPublishLock.lock()
        guard localScreenPublished, localScreenAudioPublished, activeScreenPublishID == publishID,
              activeProvider == .volc, let activeEngine = engine else {
            screenPublishLock.unlock()
            return
        }

        let frame = ByteRTCAudioFrame()
        frame.buffer = pcmData
        frame.samples = 480
        frame.channel = .stereo
        frame.sampleRate = ByteRTCAudioSampleRate(rawValue: 48000)!
        let rc = activeEngine.pushScreenAudioFrame(frame)
        if rc == 0 {
            screenAudioPushFailureStreak = 0
        } else {
            screenAudioPushFailureStreak += 1
            if screenAudioPushFailureStreak >= 10 && !screenAudioPushErrorReported {
                screenAudioPushErrorReported = true
                reportAudioRC = rc
            }
        }
        screenPublishLock.unlock()

        if let rc = reportAudioRC {
            DispatchQueue.main.async { [weak self] in
                self?.warning("黑盒共享音频推流异常（RTC \(rc)）")
            }
        }
    }

    func microphone(_ enabled: Bool) throws {
        gateCloseTimer?.cancel()
        gateCloseTimer = nil
        pttPressed = false

        switch activeProvider {
        case .volc:
            guard let room, let engine else { throw VoiceError("语音已断开") }
            if enabled {
                if let mode = ByteRTCAnsMode(rawValue: ansLevel.rawValue) {
                    _ = engine.setAnsMode(mode)
                }
                _ = engine.setCaptureVolume(Int32(micGain))
                guard engine.startAudioCapture() == 0 else { throw VoiceError("无法启动麦克风") }
                micActive = true
                let publishImmediately = (voiceMode == .freeTalk && !voiceGateEnabled)
                if publishImmediately {
                    guard room.publishStreamAudio(true) == 0 else {
                        _ = engine.stopAudioCapture()
                        micActive = false
                        throw VoiceError("频道未接受语音发布")
                    }
                    transmitting = true
                } else {
                    _ = room.publishStreamAudio(false)
                    transmitting = false
                }
            } else {
                micActive = false
                transmitting = false
                setLocalLevel(-100, linear: 0, vad: false)
                let published = room.publishStreamAudio(false)
                let stopped = engine.stopAudioCapture()
                guard stopped == 0 || published == 0 else { throw VoiceError("关闭麦克风失败，请退出频道") }
            }

        case .agora:
            guard let agoraEngine else { throw VoiceError("语音已断开") }
            if enabled {
                applyOopzAudioQuality()
                applyAgoraOopzAudioProcessing()
                agoraEngine.adjustRecordingSignalVolume(Int(micGain))
                agoraEngine.setAudioFrameDelegate(self)
                agoraEngine.enableLocalAudio(true)
                micActive = true
                let publishImmediately = (voiceMode == .freeTalk && !voiceGateEnabled)
                let opts = AgoraRtcChannelMediaOptions()
                opts.publishMicrophoneTrack = true
                agoraEngine.muteLocalAudioStream(!publishImmediately)
                _ = agoraEngine.updateChannel(with: opts)
                transmitting = publishImmediately
            } else {
                micActive = false
                transmitting = false
                setLocalLevel(-100, linear: 0, vad: false)
                resetRawMicAccumulators()
                agoraEngine.setAudioFrameDelegate(nil)
                let opts = AgoraRtcChannelMediaOptions()
                opts.publishMicrophoneTrack = false
                agoraEngine.muteLocalAudioStream(true)
                _ = agoraEngine.updateChannel(with: opts)
                agoraEngine.enableLocalAudio(false)
            }

        case .trtc:
            guard let trtcCloud else { throw VoiceError("语音已断开") }
            if enabled {
                applyTRTCOopzAudioProcessing()
                trtcCloud.setAudioFrameDelegate(self)
                trtcCloud.setAudioCaptureVolume(Int(min(micGain, 100)))
                let quality: TRTCAudioQuality = (oopzAudioQuality == .high64) ? .default : .music
                trtcCloud.startLocalAudio(quality)
                micActive = true
                let publishImmediately = (voiceMode == .freeTalk && !voiceGateEnabled)
                trtcCloud.muteLocalAudio(!publishImmediately)
                transmitting = publishImmediately
            } else {
                micActive = false
                transmitting = false
                setLocalLevel(-100, linear: 0, vad: false)
                resetRawMicAccumulators()
                trtcCloud.setAudioFrameDelegate(nil)
                trtcCloud.muteLocalAudio(true)
                trtcCloud.stopLocalAudio()
            }
        }
        changed()
    }

    func setMuted(_ muted: Bool) throws {
        isMutedPlayback = muted
        switch activeProvider {
        case .volc:
            guard engine?.setPlaybackVolume(muted ? 0 : 100) == 0 else { throw VoiceError("播放音量设置失败") }
        case .agora:
            guard let agoraEngine else { throw VoiceError("语音已断开") }
            agoraEngine.muteAllRemoteAudioStreams(muted)
            if !muted {
                agoraEngine.adjustPlaybackSignalVolume(Int(min(max(voiceVolume, 0), 400)))
                for (key, vol) in userVolumes where vol <= 0 {
                    let uid = resolveAgoraUID(for: key)
                    if uid > 0 { _ = agoraEngine.muteRemoteAudioStream(uid, mute: true) }
                }
            }
        case .trtc:
            guard let trtcCloud else { throw VoiceError("语音已断开") }
            trtcCloud.muteAllRemoteAudio(muted)
            if !muted {
                trtcCloud.setAudioPlayoutVolume(Int(min(max(voiceVolume, 0), 100)))
                for (key, vol) in userVolumes where vol <= 0 {
                    trtcCloud.muteRemoteAudio(key, mute: true)
                }
            }
        }
    }

    func setFillScreen(_ fill: Bool) {
        guard fillScreen != fill else { return }
        fillScreen = fill
        rebindVideoCanvas()
        changed()
    }

    private var surfaceReadyForRender: Bool {
        surface.window != nil && surface.bounds.width > 1 && surface.bounds.height > 1
    }

    private func enableAgoraVideoForWatch(_ kit: AgoraRtcEngineKit) {
        kit.setParameters(#"{"engine.video.enable_hw_decoder":true}"#)
        kit.enableLocalVideo(false)
        kit.enableVideo()
    }

    // Re-binds the active video renderer to `surface` once it is mounted in a UIWindow with valid bounds,
    // or after inline <-> fullscreen transitions / foreground recovery.
    func rebindVideoCanvas() {
        guard let stream = selected else { return }
        guard surfaceReadyForRender else { return }
        switch activeProvider {
        case .volc:
            guard let engine else { return }
            if !canvasBoundInWindow {
                _ = engine.setRemoteVideoCanvas(stream, withCanvas: nil)
            }
            let canvas = ByteRTCVideoCanvas()
            canvas.view = surface
            canvas.renderMode = fillScreen ? .hidden : .fit
            _ = engine.setRemoteVideoCanvas(stream, withCanvas: canvas)
            canvasBoundInWindow = true
        case .agora:
            guard let agoraEngine else { return }
            if agoraWatchExJoined, let conn = agoraWatchConn, agoraWatchRemoteUID > 0 {
                agoraEngine.muteRemoteVideoStreamEx(agoraWatchRemoteUID, mute: false, connection: conn)
                let canvas = AgoraRtcVideoCanvas()
                canvas.uid = agoraWatchRemoteUID
                canvas.view = surface
                canvas.renderMode = fillScreen ? .hidden : .fit
                agoraEngine.setupRemoteVideoEx(canvas, connection: conn)
                canvasBoundInWindow = true
            } else if agoraMainWatchUID > 0 {
                agoraEngine.muteRemoteVideoStream(agoraMainWatchUID, mute: false)
                let canvas = AgoraRtcVideoCanvas()
                canvas.uid = agoraMainWatchUID
                canvas.view = surface
                canvas.renderMode = fillScreen ? .hidden : .fit
                agoraEngine.setupRemoteVideo(canvas)
                canvasBoundInWindow = true
            }
        case .trtc:
            guard let trtcCloud, let targetUID = trtcActiveSubWatchUser else { return }
            let rp = TRTCRenderParams()
            rp.fillMode = fillScreen ? .fill : .fit
            rp.rotation = ._0
            trtcCloud.setRemoteRenderParams(targetUID, streamType: .sub, params: rp)
            if trtcSubViewStarted {
                trtcCloud.updateRemoteView(surface, streamType: .sub, forUser: targetUID)
            } else {
                trtcCloud.startRemoteView(targetUID, streamType: .sub, view: surface)
                trtcSubViewStarted = true
            }
            canvasBoundInWindow = true
        }
    }

    func handleForegroundResume() {
        guard selected != nil else { return }
        rebindVideoCanvas()
        if activeProvider == .volc, let stream = selected, screens[stream] != nil {
            // If video had stalled in background, rebind and ensure subscription stays healthy.
            if videoStatusText != nil {
                select(stream, retry: true)
            }
        }
    }

    // MARK: - Unified Screen Share Selection

    private func cancelVideoTimers() {
        firstFrameTimer?.cancel()
        firstFrameTimer = nil
        freezeTimer?.cancel()
        freezeTimer = nil
        pendingSubscribeWork?.cancel()
        pendingSubscribeWork = nil
    }

    private func clearGracePublisher() {
        graceTimer?.cancel()
        graceTimer = nil
        gracePublisher = nil
    }

    func select(_ stream: String?, retry: Bool = false, attempt: Int = 0) {
        cancelVideoTimers()
        if stream == nil {
            clearGracePublisher()
        }
        selectGeneration &+= 1
        let gen = selectGeneration

        switch activeProvider {
        case .volc:
            selectVolc(stream, retry: retry, attempt: attempt, gen: gen)
        case .agora:
            selectAgoraMain(stream, gen: gen)
        case .trtc:
            selectTRTC(stream, gen: gen)
        }
    }

    private func selectVolc(_ stream: String?, retry: Bool, attempt: Int, gen: UInt64) {
        guard let room, let engine else { return }
        let previous = selected
        if let old = previous {
            _ = engine.setRemoteVideoCanvas(old, withCanvas: nil)
            _ = room.subscribeStreamVideo(old, subscribe: false)
        }
        selected = nil
        videoStatusText = nil

        guard let stream, screens[stream] != nil else {
            syncAudio()
            changed()
            return
        }

        selected = stream
        canvasBoundInWindow = false
        videoStatusText = attempt > 0 ? "正在重连共享画面（第 \(attempt) 次）..." : "正在接收共享画面..."
        syncAudio()
        changed()

        let performSubscribe: () -> Void = { [weak self] in
            guard let self, self.selectGeneration == gen,
                  self.activeProvider == .volc,
                  let room = self.room, let engine = self.engine,
                  self.screens[stream] != nil else { return }
            let canvas = ByteRTCVideoCanvas()
            canvas.view = self.surface
            canvas.renderMode = self.fillScreen ? .hidden : .fit
            if self.surfaceReadyForRender {
                _ = engine.setRemoteVideoCanvas(stream, withCanvas: canvas)
                self.canvasBoundInWindow = true
            } else {
                _ = engine.setRemoteVideoCanvas(stream, withCanvas: canvas)
                self.canvasBoundInWindow = false
            }
            if room.subscribeStreamVideo(stream, subscribe: true) == 0 {
                let waitSeconds: Double = attempt == 0 ? 6 : (attempt == 1 ? 8 : 10)
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, self.selectGeneration == gen, self.selected == stream else { return }
                    if attempt < 3 {
                        self.select(stream, retry: true, attempt: attempt + 1)
                    } else {
                        self.videoStatusText = "暂未收到画面，可点击「重连画面」重试"
                        self.warning("尚未收到共享画面，请检查网络或点击重连画面")
                        self.changed()
                    }
                }
                self.firstFrameTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + waitSeconds, execute: timer)
            } else {
                _ = engine.setRemoteVideoCanvas(stream, withCanvas: nil)
                self.selected = nil
                self.videoStatusText = nil
                self.warning("共享画面订阅失败，请重新选择")
                self.syncAudio()
                self.changed()
            }
        }

        // When re-subscribing the same stream (retry/reconnect), give VolcEngineRTC a brief
        // 180ms gap between unsubscribe and subscribe so it never coalesces/drops the resubscribe.
        if previous == stream || retry {
            let work = DispatchWorkItem(block: performSubscribe)
            pendingSubscribeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        } else {
            performSubscribe()
        }
    }

    private func stopAgoraWatchInternal() {
        if let conn = agoraWatchConn, let agoraEngine {
            if agoraWatchRemoteUID > 0 {
                let clear = AgoraRtcVideoCanvas()
                clear.uid = agoraWatchRemoteUID
                clear.view = nil
                agoraEngine.setupRemoteVideoEx(clear, connection: conn)
            }
            agoraEngine.leaveChannelEx(conn, leaveChannelBlock: nil)
        }
        if agoraMainWatchUID > 0, let agoraEngine {
            let clear = AgoraRtcVideoCanvas()
            clear.uid = agoraMainWatchUID
            clear.view = nil
            agoraEngine.setupRemoteVideo(clear)
        }
        agoraWatchConn = nil
        agoraWatchProxy = nil
        agoraWatchAnchorUID = 0
        agoraWatchRemoteUID = 0
        agoraWatchVideoReceived = false
        agoraWatchExJoined = false
        agoraMainWatchUID = 0
        canvasBoundInWindow = false
    }

    private func selectAgoraMain(_ stream: String?, gen: UInt64) {
        stopAgoraWatchInternal()
        selected = nil
        videoStatusText = nil
        guard let stream, let agoraEngine else {
            changed()
            return
        }
        let cleanKey = stream.hasPrefix("oopz-watch:") ? String(stream.dropFirst("oopz-watch:".count)) : stream
        let targetUID = resolveAgoraUID(for: cleanKey)
        guard targetUID > 0 else {
            warning("未能解析 Oopz 主播视频 UID")
            changed()
            return
        }
        enableAgoraVideoForWatch(agoraEngine)
        agoraEngine.muteAllRemoteVideoStreams(false)
        agoraEngine.muteRemoteVideoStream(targetUID, mute: false)
        agoraMainWatchUID = targetUID
        selected = stream
        videoStatusText = "正在接收 Oopz 共享画面..."
        let canvas = AgoraRtcVideoCanvas()
        canvas.uid = targetUID
        canvas.view = surface
        canvas.renderMode = fillScreen ? .hidden : .fit
        agoraEngine.setupRemoteVideo(canvas)
        canvasBoundInWindow = surfaceReadyForRender

        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.selectGeneration == gen, self.selected == stream else { return }
            self.videoStatusText = "暂未收到画面，可点击「重连画面」重试"
            self.changed()
        }
        firstFrameTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timer)
        changed()
    }

    func selectOopzAgoraWatchEx(streamID: String, publisher: String, token: String, roomID: String,
                                localUID: UInt, anchorUID: UInt) {
        guard activeProvider == .agora, let agoraEngine else { return }
        cancelVideoTimers()
        stopAgoraWatchInternal()
        selectGeneration &+= 1
        let gen = selectGeneration

        screens[streamID] = publisher
        selected = streamID
        agoraWatchAnchorUID = anchorUID
        agoraWatchVideoReceived = false
        videoStatusText = "正在连接 Oopz 共享通道..."
        enableAgoraVideoForWatch(agoraEngine)

        let conn = AgoraRtcConnection()
        conn.channelId = roomID
        conn.localUid = localUID

        let adoptVideoUID: (UInt, Bool) -> Void = { [weak self] uid, markDecoded in
            guard let self, self.selectGeneration == gen, self.agoraWatchExJoined else { return }
            guard uid != 0, uid != localUID else { return }
            // Oopz screen-share Ex senders join with a random numeric UID (often distinct from their voice commonID)
            // and may share the same channelId as the main voice room. Always adopt the real video sender UID
            // before any video has decoded, or whenever it matches the active remote UID / dedicated screen room.
            let shouldAdopt = !self.agoraWatchVideoReceived ||
                self.agoraWatchRemoteUID == 0 ||
                self.agoraWatchRemoteUID == uid ||
                roomID != self.agoraMainChannel
            if shouldAdopt {
                self.bindAgoraExRemoteVideo(uid: uid, conn: conn)
                if markDecoded {
                    self.agoraWatchVideoReceived = true
                    self.firstFrameTimer?.cancel()
                    self.firstFrameTimer = nil
                    if self.videoStatusText != nil {
                        self.videoStatusText = nil
                        self.changed()
                    }
                }
            }
        }

        let proxy = AgoraWatchProxy()
        proxy.onJoinSuccess = { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.selectGeneration == gen, self.agoraWatchExJoined,
                      let engine = self.agoraEngine else { return }
                engine.muteAllRemoteVideoStreamsEx(false, connection: conn)
                if self.agoraWatchRemoteUID > 0 {
                    self.bindAgoraExRemoteVideo(uid: self.agoraWatchRemoteUID, conn: conn)
                }
            }
        }
        proxy.onUserJoined = { [weak self] uid in
            DispatchQueue.main.async {
                guard let self, self.selectGeneration == gen, self.agoraWatchExJoined else { return }
                if self.agoraWatchRemoteUID == 0 && uid != localUID && roomID != self.agoraMainChannel {
                    self.bindAgoraExRemoteVideo(uid: uid, conn: conn)
                }
            }
        }
        proxy.onUserOffline = { [weak self] uid in
            DispatchQueue.main.async {
                guard let self, self.selectGeneration == gen, self.agoraWatchExJoined else { return }
                if self.agoraWatchRemoteUID == uid {
                    self.agoraWatchRemoteUID = 0
                    self.agoraWatchVideoReceived = false
                    self.videoStatusText = "等待对方恢复共享画面..."
                    self.changed()
                }
            }
        }
        proxy.onRemoteVideoState = { [weak self] uid, state, _ in
            DispatchQueue.main.async {
                guard let self, self.selectGeneration == gen, self.agoraWatchExJoined else { return }
                guard uid != localUID else { return }
                if state == .starting || state == .decoding {
                    adoptVideoUID(uid, state == .decoding)
                } else if state == .failed && (self.agoraWatchRemoteUID == 0 || self.agoraWatchRemoteUID == uid) {
                    self.videoStatusText = "Oopz 共享画面接收异常，可点击重连"
                    self.changed()
                } else if state == .stopped && self.agoraWatchRemoteUID == uid {
                    self.agoraWatchVideoReceived = false
                    self.videoStatusText = "对方已暂停共享画面"
                    self.changed()
                }
            }
        }
        proxy.onFirstRemoteVideoDecoded = { uid in
            DispatchQueue.main.async { adoptVideoUID(uid, true) }
        }
        proxy.onFirstRemoteVideoFrame = { uid in
            DispatchQueue.main.async { adoptVideoUID(uid, true) }
        }
        proxy.onConnectionChanged = { [weak self] state, _ in
            DispatchQueue.main.async {
                guard let self, self.selectGeneration == gen, self.agoraWatchExJoined else { return }
                if state == .failed {
                    self.videoStatusText = "Oopz 共享通道连接失败，请重连"
                    self.changed()
                }
            }
        }
        proxy.onError = { [weak self] errCode in
            DispatchQueue.main.async {
                guard let self, self.selectGeneration == gen, self.agoraWatchExJoined else { return }
                let code = errCode.rawValue
                if code == 109 || code == 110 {
                    self.videoStatusText = "Oopz 共享观看凭据已失效，请点击重连"
                    self.changed()
                }
            }
        }

        let opts = AgoraRtcChannelMediaOptions()
        opts.channelProfile = .liveBroadcasting
        opts.clientRoleType = .audience
        opts.autoSubscribeVideo = true
        opts.autoSubscribeAudio = sharedSound && (roomID != agoraMainChannel)
        opts.publishMicrophoneTrack = false
        opts.publishCameraTrack = false

        let rc = agoraEngine.joinChannelEx(byToken: token, connection: conn, delegate: proxy, mediaOptions: opts, joinSuccess: nil)
        if rc == 0 {
            agoraWatchConn = conn
            agoraWatchProxy = proxy
            agoraWatchExJoined = true
            agoraEngine.muteAllRemoteVideoStreamsEx(false, connection: conn)
            if anchorUID > 0 {
                bindAgoraExRemoteVideo(uid: anchorUID, conn: conn)
            }
            let timer = DispatchWorkItem { [weak self] in
                guard let self, self.selectGeneration == gen, self.selected == streamID else { return }
                if self.videoStatusText != nil {
                    self.videoStatusText = "尚未收到画面，可点击「重连画面」重试"
                    self.changed()
                }
            }
            firstFrameTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timer)
        } else {
            selected = nil
            videoStatusText = nil
            warning("连接 Oopz 屏幕共享失败（Agora \(rc)）")
        }
        changed()
    }

    private func bindAgoraExRemoteVideo(uid: UInt, conn: AgoraRtcConnection) {
        guard let agoraEngine, uid > 0 else { return }
        if agoraWatchRemoteUID != 0 && agoraWatchRemoteUID != uid {
            let clear = AgoraRtcVideoCanvas()
            clear.uid = agoraWatchRemoteUID
            clear.view = nil
            agoraEngine.setupRemoteVideoEx(clear, connection: conn)
        }
        agoraWatchRemoteUID = uid
        agoraEngine.muteRemoteVideoStreamEx(uid, mute: false, connection: conn)
        let canvas = AgoraRtcVideoCanvas()
        canvas.uid = uid
        canvas.view = surface
        canvas.renderMode = fillScreen ? .hidden : .fit
        agoraEngine.setupRemoteVideoEx(canvas, connection: conn)
        canvasBoundInWindow = surfaceReadyForRender
        if conn.channelId != agoraMainChannel {
            let vol = sharedSound ? Int(min(max(shareVolume, 0), 400)) : 0
            agoraEngine.adjustUserPlaybackSignalVolumeEx(uid, volume: vol, connection: conn)
        }
    }

    private func selectTRTC(_ stream: String?, gen: UInt64) {
        if let prev = trtcActiveSubWatchUser {
            trtcCloud?.stopRemoteView(prev, streamType: .sub)
            trtcActiveSubWatchUser = nil
        }
        trtcSubViewStarted = false
        canvasBoundInWindow = false
        selected = nil
        videoStatusText = nil
        guard let stream, let trtcCloud else {
            changed()
            return
        }
        let targetUID = stream.hasPrefix("oopz-watch:") ? String(stream.dropFirst("oopz-watch:".count)) : stream
        selected = stream
        trtcActiveSubWatchUser = targetUID
        videoStatusText = "正在接收 Oopz 共享画面..."
        trtcCloud.muteRemoteVideoStream(targetUID, streamType: .sub, mute: false)
        let rp = TRTCRenderParams()
        rp.fillMode = fillScreen ? .fill : .fit
        rp.rotation = ._0
        trtcCloud.setRemoteRenderParams(targetUID, streamType: .sub, params: rp)
        trtcCloud.startRemoteView(targetUID, streamType: .sub, view: surface)
        trtcSubViewStarted = true
        canvasBoundInWindow = surfaceReadyForRender

        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.selectGeneration == gen, self.selected == stream else { return }
            if self.videoStatusText != nil {
                self.videoStatusText = "尚未收到画面，可点击「重连画面」重试"
                self.changed()
            }
        }
        firstFrameTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timer)
        changed()
    }

    func syncAudio() {
        switch activeProvider {
        case .volc:
            guard let room else { return }
            var wanted = Set(voiceTracks.keys)
            if sharedSound, let selected, let publisher = screens[selected] {
                wanted.formUnion(screenAudio.compactMap { $0.value == publisher ? $0.key : nil })
            }
            for id in subscribedAudio.subtracting(wanted) {
                _ = room.subscribeStreamAudio(id, subscribe: false)
                subscribedAudio.remove(id)
            }
            for id in wanted.subtracting(subscribedAudio) {
                if room.subscribeStreamAudio(id, subscribe: true) == 0 {
                    subscribedAudio.insert(id)
                    applyVolume(id)
                }
            }
        case .agora:
            guard agoraWatchExJoined, let conn = agoraWatchConn, conn.channelId != agoraMainChannel, let agoraEngine else { return }
            let opts = AgoraRtcChannelMediaOptions()
            opts.autoSubscribeAudio = sharedSound
            agoraEngine.updateChannelEx(with: opts, connection: conn)
            if agoraWatchRemoteUID > 0 {
                let vol = sharedSound ? Int(min(max(shareVolume, 0), 400)) : 0
                agoraEngine.adjustUserPlaybackSignalVolumeEx(agoraWatchRemoteUID, volume: vol, connection: conn)
            }
        case .trtc:
            break
        }
    }

    private func resetRawMicAccumulators() {
        micMeterLock.lock()
        rawMicPeakDB = -100
        rawMicPeakLinear = 0
        rawMicFrameCount = 0
        micMeterLock.unlock()
    }

    private func detachAllAndExtractVolcTeardown() -> (volcRoom: ByteRTCRoomEx?, volcEngine: ByteRTCEngineEx?) {
        sessionToken = UUID()
        cancelVideoTimers()
        clearGracePublisher()
        gateCloseTimer?.cancel()
        gateCloseTimer = nil

        // Volc detach on main thread; blocking leave/destroy runs on volcLifecycleQueue.
        resolveVisibilityWaiters(result: .failure(VoiceError("语音连接已断开")))
        resolveVolcJoinWaiters(result: .failure(VoiceError("语音连接已断开")))
        volcUserVisible = true
        stopHeyboxScreenPublish()
        let oldRoom = room
        oldRoom?.delegate = nil
        oldRoom?.delegateEx = nil
        if let old = selected, activeProvider == .volc {
            _ = engine?.setRemoteVideoCanvas(old, withCanvas: nil)
            _ = oldRoom?.subscribeStreamVideo(old, subscribe: false)
        }
        _ = engine?.stopAudioCapture()
        room = nil
        screenPublishLock.lock()
        let oldEngine = engine
        engine = nil
        screenPublishLock.unlock()

        // Agora teardown
        stopAgoraWatchInternal()
        if let agoraEngine {
            agoraEngine.delegate = nil
            agoraEngine.setAudioFrameDelegate(nil)
            agoraEngine.leaveChannel(nil)
            AgoraRtcEngineKit.destroy()
            self.agoraEngine = nil
        }
        agoraMainProxy = nil
        agoraMainChannel = ""
        agoraLocalAccount = ""
        agoraUIDToAccount.removeAll()
        agoraAccountToUID.removeAll()

        // TRTC teardown
        if let trtcCloud {
            if let prev = trtcActiveSubWatchUser {
                trtcCloud.stopRemoteView(prev, streamType: .sub)
                trtcActiveSubWatchUser = nil
            }
            if let proxy = trtcDelegateProxy {
                trtcCloud.removeDelegate(proxy)
            }
            trtcCloud.setAudioFrameDelegate(nil)
            trtcCloud.stopLocalAudio()
            trtcCloud.exitRoom()
            self.trtcCloud = nil
        }
        trtcDelegateProxy = nil
        trtcLocalUser = ""
        trtcSubViewStarted = false
        volcLocalUser = ""
        canvasBoundInWindow = false
        userVolumes.removeAll()
        resetRawMicAccumulators()
        lastRawMicFrameAt = 0
        lastSDKLocalReportAt = 0
        lastSDKLocalVAD = false

        voiceTracks.removeAll()
        subscribedAudio.removeAll()
        screenAudio.removeAll()
        screens.removeAll()
        speakingUsers.removeAll()
        selected = nil
        videoStatusText = nil
        sharedSound = true
        fillScreen = false
        micActive = false
        transmitting = false
        pttPressed = false
        isMutedPlayback = false
        setLocalLevel(-100, linear: 0, vad: false)

        return (oldRoom, oldEngine)
    }

    func disconnect() {
        let (oldRoom, oldEngine) = detachAllAndExtractVolcTeardown()
        guard oldRoom != nil || oldEngine != nil else { return }
        Self.volcLifecycleQueue.sync {
            _ = oldRoom?.leave()
            oldRoom?.destroy()
            if let oldEngine {
                _ = VDVolcExSetLocalEncodedObserver(oldEngine, 0)
                ByteRTCEngineEx.destroyMulti(oldEngine)
            }
        }
    }

    func disconnectAsync() async {
        let (oldRoom, oldEngine) = detachAllAndExtractVolcTeardown()
        guard oldRoom != nil || oldEngine != nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.volcLifecycleQueue.async {
                _ = oldRoom?.leave()
                oldRoom?.destroy()
                if let oldEngine {
                    _ = VDVolcExSetLocalEncodedObserver(oldEngine, 0)
                    ByteRTCEngineEx.destroyMulti(oldEngine)
                }
                continuation.resume()
            }
        }
    }

    // MARK: - VolcEngineRTC Delegates

    func rtcEngine(_ engine: ByteRTCEngine, onFirstRemoteVideoFrameRendered streamId: String,
                   info: ByteRTCStreamInfo, withFrameInfo frameInfo: ByteRTCVideoFrameInfo) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine === engine, self.selected == streamId else { return }
            self.firstFrameTimer?.cancel()
            self.firstFrameTimer = nil
            self.freezeTimer?.cancel()
            self.freezeTimer = nil
            if self.videoStatusText != nil {
                self.videoStatusText = nil
                self.changed()
            }
        }
    }

    func rtcEngine(_ engine: ByteRTCEngine, onVideoFrameSendStateChanged streamId: String,
                   info: ByteRTCStreamInfo, rtcUser user: ByteRTCUser, state: ByteRTCFirstFrameSendState) {
        guard info.isScreen || info.streamIndex == 1 else { return }
        let label: String
        switch state.rawValue {
        case 0: label = "正在发首帧"
        case 1: label = "已发首帧"
        case 2: label = "首帧发送失败"
        default: label = "发帧态(\(state.rawValue))"
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine === engine else { return }
            self.screenPublishLock.lock()
            let active = self.localScreenPublished
            if active {
                self.screenSendStateLabel = label
            }
            self.screenPublishLock.unlock()
            if active {
                self.refreshScreenTelemetryOnMain()
            }
        }
    }

    func rtcEngine(_ engine: ByteRTCEngine, onRemoteVideoStateChanged streamId: String,
                   info: ByteRTCStreamInfo, withVideoState state: ByteRTCRemoteVideoState,
                   withVideoStateReason reason: ByteRTCRemoteVideoStateChangeReason) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine === engine, self.selected == streamId else { return }
            if state.rawValue == 2 { // Decoding — keep firstFrameTimer active until onFirstRemoteVideoFrameRendered confirms rendering!
                self.freezeTimer?.cancel()
                self.freezeTimer = nil
                if self.firstFrameTimer == nil && self.videoStatusText != nil {
                    self.videoStatusText = nil
                    self.changed()
                }
            } else if (state.rawValue == 3 || state.rawValue == 4), // Frozen or Failed
                      self.freezeTimer == nil, self.firstFrameTimer == nil {
                self.videoStatusText = "画面卡顿，正在自动恢复..."
                self.changed()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.selected == streamId else { return }
                    self.select(streamId, retry: true, attempt: 1)
                }
                self.freezeTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
            }
        }
    }

    func rtcEngine(_ engine: ByteRTCEngine, onLocalAudioPropertiesReport audioPropertiesInfos: [ByteRTCLocalAudioPropertiesInfo]) {
        var maxDB = -100
        var maxLinear = 0
        var detectedVAD = false
        for item in audioPropertiesInfos {
            let props = item.audioPropertiesInfo
            if props.nonlinearVolume > maxDB { maxDB = props.nonlinearVolume }
            if props.linearVolume > maxLinear { maxLinear = props.linearVolume }
            if props.vad == 1 { detectedVAD = true }
        }
        let clampedDB = min(max(maxDB, -100), 0)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine === engine else { return }
            self.updateLocalGate(clampedDB: clampedDB, linear: maxLinear, vad: detectedVAD)
        }
    }

    func rtcEngine(_ engine: ByteRTCEngine, onRemoteAudioPropertiesReport audioPropertiesInfos: [ByteRTCRemoteAudioPropertiesInfo],
                   totalRemoteVolume: Int) {
        var nextSpeaking = Set<String>()
        for item in audioPropertiesInfos {
            let props = item.audioPropertiesInfo
            if props.linearVolume >= 18 || props.nonlinearVolume >= -48 {
                let uid = item.streamInfo.userId
                if !uid.isEmpty { nextSpeaking.insert(uid) }
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine === engine else { return }
            if self.speakingUsers != nextSpeaking {
                self.speakingUsers = nextSpeaking
                self.changed()
            }
        }
    }

    private func receive(_ sender: ByteRTCRoom, _ work: @escaping (Media) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.room === sender else { return }
            work(self)
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onRoomStateChanged roomId: String, withUid uid: String,
                 state: Int, extraInfo: String) {
        receive(rtcRoom) { media in
            if state == 0 {
                media.resolveVolcJoinWaiters(result: .success(()))
                media.syncAudio()
                // On silent reconnect, re-subscribe active screen video if still available.
                if let active = media.selected, media.screens[active] != nil {
                    media.select(active, retry: true)
                }
                media.joined()
            } else if state < 0 {
                let err = VoiceError("RTC 连接已结束（\(state)）")
                media.resolveVolcJoinWaiters(result: .failure(err))
                media.failed(state, err.localizedDescription)
            }
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onUserPublishStreamVideo id: String,
                 info: ByteRTCStreamInfo, isPublish: Bool) {
        guard info.isScreen || info.streamIndex == 1 else { return }
        let publisher = info.userId
        receive(rtcRoom) { media in
            guard media.volcLocalUser.isEmpty || publisher != media.volcLocalUser else { return }
            if isPublish {
                let wasSelected = (media.selected == id)
                media.screens[id] = publisher
                if wasSelected {
                    // Sharer restarted on the same stream ID; re-subscribe cleanly.
                    media.select(id, retry: true)
                } else if media.selected == nil, media.gracePublisher == publisher {
                    media.clearGracePublisher()
                    media.select(id)
                }
            } else {
                media.screens.removeValue(forKey: id)
                if media.selected == id {
                    // Keep a 6s grace window so if the sharer switches window / restarts, viewing resumes automatically.
                    media.select(nil)
                    media.gracePublisher = publisher
                    let work = DispatchWorkItem { [weak media] in
                        media?.gracePublisher = nil
                        media?.graceTimer = nil
                    }
                    media.graceTimer = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
                }
            }
            media.syncAudio()
            media.changed()
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onUserPublishStreamAudio id: String,
                 info: ByteRTCStreamInfo, isPublish: Bool) {
        let screen = info.isScreen || info.streamIndex == 1
        let publisher = info.userId
        receive(rtcRoom) { media in
            if screen { media.screenAudio[id] = isPublish ? publisher : nil }
            else if isPublish { media.voiceTracks[id] = publisher }
            else { media.voiceTracks.removeValue(forKey: id) }
            media.syncAudio()
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onUserVisibilityChanged currentUserVisibility: Bool,
                 errorCode: ByteRTCUserVisibilityChangeError) {
        receive(rtcRoom) { media in
            media.volcUserVisible = currentUserVisibility
            if errorCode.rawValue == 0 && currentUserVisibility {
                media.resolveVisibilityWaiters(result: .success(()))
            } else if errorCode.rawValue != 0 {
                media.resolveVisibilityWaiters(result: .failure(VoiceError("切换发言可见状态失败（RTC \(errorCode.rawValue)）")))
            }
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onStreamPublishSuccess userId: String, isScreen: Bool) {
        guard isScreen else { return }
        receive(rtcRoom) { media in
            media.screenPublishLock.lock()
            let active = media.localScreenPublished
            let pubID = media.activeScreenPublishID
            if active {
                media.screenPublishConfirmed = true
                media.screenPublishStateLabel = "已发布"
                media.screenPublishRetryCount = 0
            }
            media.screenPublishLock.unlock()
            guard active, pubID != 0 else { return }
            media.refreshScreenTelemetryOnMain()
            media.resendLastScreenFrameAsync(expectedPublishID: pubID)
        }
    }

    @objc(rtcRoom:onLocalStreamStats:info:stats:)
    func rtcRoom(_ rtcRoom: ByteRTCRoom, onLocalStreamStats streamId: String,
                 info: ByteRTCStreamInfo, stats: ByteRTCLocalStreamStats) {
        guard info.isScreen || info.streamIndex == 1 || stats.videoStats.isScreen else { return }
        let v = stats.videoStats
        let inFPS = Int(v.inputFrameRate)
        let encFPS = Int(v.encoderOutputFrameRate)
        let encKbps = Int(v.encodedBitrate)
        let sentFPS = Int(v.sentFrameRate)
        let sentKbps = Int(v.sentKBitrate.rounded())
        let encW = Int(v.encodedFrameWidth)
        let encH = Int(v.encodedFrameHeight)
        receive(rtcRoom) { media in
            media.screenPublishLock.lock()
            let active = media.localScreenPublished
            if active {
                media.screenInputFPS = inFPS
                media.screenEncFPS = encFPS
                media.screenEncKbps = encKbps
                media.screenEncW = encW
                media.screenEncH = encH
                media.screenSentFPS = sentFPS
                media.screenSentKbps = sentKbps
            }
            media.screenPublishLock.unlock()
            guard active else { return }
            media.refreshScreenTelemetryOnMain()
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onVideoPublishStateChanged streamId: String,
                 info: ByteRTCStreamInfo, state: ByteRTCPublishState, reason: ByteRTCPublishStateChangeReason) {
        guard info.isScreen || info.streamIndex == 1 else { return }
        receive(rtcRoom) { media in
            if state.rawValue == 0 {
                media.screenPublishLock.lock()
                let active = media.localScreenPublished
                let pubID = media.activeScreenPublishID
                if active {
                    media.screenPublishConfirmed = true
                    media.screenPublishStateLabel = "已发布"
                    media.screenPublishRetryCount = 0
                }
                media.screenPublishLock.unlock()
                if active && pubID != 0 {
                    media.refreshScreenTelemetryOnMain()
                    media.resendLastScreenFrameAsync(expectedPublishID: pubID)
                }
                return
            }
            guard state.rawValue == 1, reason.rawValue >= 2 else { return }
            media.screenPublishLock.lock()
            let wasActive = media.localScreenPublished
            let pubID = media.activeScreenPublishID
            let includeAudio = media.localScreenAudioPublished
            let retries = media.screenPublishRetryCount
            if wasActive && reason.rawValue == 6 && retries < 2 {
                media.screenPublishRetryCount = retries + 1
                media.screenPublishStateLabel = "受限(6)重试中"
                media.screenPublishLock.unlock()
                media.refreshScreenTelemetryOnMain()
                _ = media.room?.setUserVisibility(true)
                media.screenPublishRetryWork?.cancel()
                let work = DispatchWorkItem { [weak media] in
                    guard let media, let room = media.room else { return }
                    media.screenPublishLock.lock()
                    let stillActive = media.localScreenPublished && media.activeScreenPublishID == pubID
                    media.screenPublishLock.unlock()
                    guard stillActive else { return }
                    let mt: ByteRTCMediaStreamType = includeAudio ? .both : .video
                    _ = room.publishStream(.indexScreen, mediaStreamType: mt)
                }
                media.screenPublishRetryWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
                return
            }
            media.localScreenPublished = false
            media.screenPublishStateLabel = "已停止(\(reason.rawValue))"
            media.screenPublishLock.unlock()
            media.stopScreenTelemetryTimer()
            if wasActive {
                media.localScreenTelemetry = nil
                media.localScreenSendingActive = false
                media.changed()
                media.screenShareStopped("频道停止了屏幕共享发布（\(reason.rawValue)）")
            }
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onAudioPublishStateChanged streamId: String,
                 info: ByteRTCStreamInfo, state: ByteRTCPublishState, reason: ByteRTCPublishStateChangeReason) {
        guard state.rawValue == 1, reason.rawValue >= 2 else { return }
        if info.isScreen || info.streamIndex == 1 {
            receive(rtcRoom) { media in
                media.screenPublishLock.lock()
                let wasAudio = media.localScreenAudioPublished
                media.localScreenAudioPublished = false
                media.screenPublishLock.unlock()
                if wasAudio {
                    media.screenAudioStopped("频道停止了共享音频发布（\(reason.rawValue)）")
                }
            }
            return
        }
        receive(rtcRoom) { media in
            media.gateCloseTimer?.cancel()
            media.gateCloseTimer = nil
            media.micActive = false
            media.transmitting = false
            media.pttPressed = false
            media.setLocalLevel(-100, linear: 0, vad: false)
            _ = media.engine?.stopAudioCapture()
            media.micStopped()
            media.warning("频道停止了麦克风发布（\(reason.rawValue)）")
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onVideoSubscribeStateChanged streamId: String,
                 info: ByteRTCStreamInfo, state: ByteRTCSubscribeState, reason: ByteRTCSubscribeStateChangeReason) {
        receive(rtcRoom) { media in
            guard media.selected == streamId else { return }
            if state.rawValue == 0 { // Subscribed
                return
            }
            // Reason 4 (StreamFailed5xx) and 5 (StreamFailed404) are transient: SDK auto-retries.
            // Do NOT tear down `selected` immediately; let our recovery timer handle persistent stalls.
            if reason.rawValue == 4 || reason.rawValue == 5 {
                if media.videoStatusText == nil {
                    media.videoStatusText = "共享流波动，正在恢复..."
                    media.changed()
                }
                if media.firstFrameTimer == nil && media.freezeTimer == nil {
                    let work = DispatchWorkItem { [weak media] in
                        guard let media, media.selected == streamId else { return }
                        media.select(streamId, retry: true, attempt: 1)
                    }
                    media.freezeTimer = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
                }
                return
            }
            // Permanent errors (6 = OverStreamSubscribeLimit, 7 = NoSubscribePermission)
            if reason.rawValue >= 6 {
                media.select(nil)
                media.warning("共享画面订阅失败（\(reason.rawValue)）")
            }
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onAudioSubscribeStateChanged streamId: String,
                 info: ByteRTCStreamInfo, state: ByteRTCSubscribeState, reason: ByteRTCSubscribeStateChangeReason) {
        guard state.rawValue == 1, reason.rawValue >= 6 else { return }
        receive(rtcRoom) { media in
            guard media.subscribedAudio.remove(streamId) != nil else { return }
            media.warning("音轨订阅失败（\(reason.rawValue)）")
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onUserLeave uid: String, reason: ByteRTCUserOfflineReason) {
        receive(rtcRoom) { media in
            media.voiceTracks = media.voiceTracks.filter { $0.value != uid }
            media.screens = media.screens.filter { $0.value != uid }
            media.screenAudio = media.screenAudio.filter { $0.value != uid }
            media.speakingUsers.remove(uid)
            if let id = media.selected, media.screens[id] == nil { media.select(nil) }
            media.syncAudio()
            media.changed()
        }
    }

    // MARK: - Agora Main Channel Handlers (called on main queue from AgoraMainProxy)

    fileprivate func handleAgoraDidJoin(engine: AgoraRtcEngineKit, token: UUID, channel: String, uid: UInt) {
        guard sessionToken == token, agoraEngine === engine else { return }
        if !agoraLocalAccount.isEmpty {
            agoraUIDToAccount[uid] = agoraLocalAccount
            agoraAccountToUID[agoraLocalAccount] = uid
        }
        // Re-apply Oopz audio processing right after channel join (mirrors Oopz desktop fix for first-join AINS).
        applyAgoraOopzAudioProcessing()
        joined()
    }

    fileprivate func handleAgoraError(engine: AgoraRtcEngineKit, token: UUID, code: Int) {
        guard sessionToken == token, agoraEngine === engine else { return }
        if code == 109 || code == 110 {
            failed(-1000 - abs(code), "Oopz 语音凭据已失效（Agora \(code)）")
        }
    }

    fileprivate func handleAgoraRequestToken(engine: AgoraRtcEngineKit, token: UUID) {
        guard sessionToken == token, agoraEngine === engine else { return }
        failed(-1109, "Oopz 语音凭据已过期，请重新加入")
    }

    fileprivate func handleAgoraConnectionChanged(engine: AgoraRtcEngineKit, token: UUID,
                                                  state: AgoraConnectionState, reason: AgoraConnectionChangedReason) {
        guard sessionToken == token, agoraEngine === engine else { return }
        if state == .connected {
            joined()
        } else if state == .failed {
            let failCode: Int
            if reason == .reasonTokenExpired { failCode = -1109 }
            else if reason == .reasonInvalidToken { failCode = -1110 }
            else { failCode = -1005 }
            failed(failCode, "Oopz Agora 连接断开（\(reason.rawValue)）")
        }
    }

    fileprivate func handleAgoraUserJoined(engine: AgoraRtcEngineKit, token: UUID, uid: UInt) {
        guard sessionToken == token, agoraEngine === engine else { return }
        let numKey = String(uid)
        if let info = engine.getUserInfo(byUid: uid, withError: nil),
           let acct = info.userAccount, !acct.isEmpty {
            agoraUIDToAccount[uid] = acct
            agoraAccountToUID[acct] = uid
            if let pending = userVolumes[acct] ?? userVolumes[numKey] {
                applyPerUserVolume(userID: acct, commonID: numKey, volume: pending)
            }
        } else if let pending = userVolumes[numKey] {
            applyPerUserVolume(userID: numKey, commonID: numKey, volume: pending)
        }
    }

    fileprivate func handleAgoraUpdatedUserInfo(engine: AgoraRtcEngineKit, token: UUID, account: String, uid: UInt) {
        guard sessionToken == token, agoraEngine === engine else { return }
        agoraUIDToAccount[uid] = account
        agoraAccountToUID[account] = uid
        let numKey = String(uid)
        if let pending = userVolumes[account] ?? userVolumes[numKey] {
            applyPerUserVolume(userID: account, commonID: numKey, volume: pending)
        }
        if screens[numKey] == numKey {
            screens[numKey] = account
            changed()
        }
    }

    fileprivate func handleAgoraUserOffline(engine: AgoraRtcEngineKit, token: UUID, uid: UInt) {
        guard sessionToken == token, agoraEngine === engine else { return }
        let numKey = String(uid)
        let acct = agoraUIDToAccount[uid]
        speakingUsers.remove(numKey)
        if let acct { speakingUsers.remove(acct) }
        screens.removeValue(forKey: numKey)
        if let acct { screens.removeValue(forKey: acct) }
        if agoraMainWatchUID == uid {
            select(nil)
        }
        changed()
    }

    fileprivate func handleAgoraRemoteVideoState(engine: AgoraRtcEngineKit, token: UUID, uid: UInt, state: AgoraVideoRemoteState) {
        guard sessionToken == token, agoraEngine === engine else { return }
        let numKey = String(uid)
        var publisher = agoraUIDToAccount[uid] ?? numKey
        if publisher == numKey, let info = engine.getUserInfo(byUid: uid, withError: nil),
           let acct = info.userAccount, !acct.isEmpty {
            agoraUIDToAccount[uid] = acct
            agoraAccountToUID[acct] = uid
            publisher = acct
        }
        if state == .starting || state == .decoding {
            screens[numKey] = publisher
            if agoraMainWatchUID == uid && state == .decoding {
                firstFrameTimer?.cancel()
                firstFrameTimer = nil
                videoStatusText = nil
            }
            changed()
        } else if state == .stopped {
            screens.removeValue(forKey: numKey)
            if agoraMainWatchUID == uid {
                select(nil)
            }
            changed()
        }
    }

    fileprivate func handleAgoraFirstRemoteVideoDecoded(engine: AgoraRtcEngineKit, token: UUID, uid: UInt) {
        guard sessionToken == token, agoraEngine === engine else { return }
        if agoraMainWatchUID == uid {
            firstFrameTimer?.cancel()
            firstFrameTimer = nil
            if videoStatusText != nil {
                videoStatusText = nil
                changed()
            }
        }
    }

    fileprivate func handleAgoraVolumeIndication(engine: AgoraRtcEngineKit, token: UUID,
                                                 speakers: [(uid: UInt, volume: Int, vad: Bool)]) {
        guard sessionToken == token, agoraEngine === engine else { return }
        var nextSpeaking = Set<String>()
        var sawLocal = false
        var sawRemote = false
        var localVol = 0
        var localVad = false
        for sp in speakers {
            if sp.uid == 0 {
                sawLocal = true
                localVol = sp.volume
                localVad = sp.vad
            } else {
                sawRemote = true
                if sp.volume >= 15 {
                    let key = agoraUIDToAccount[sp.uid] ?? String(sp.uid)
                    nextSpeaking.insert(key)
                    nextSpeaking.insert(String(sp.uid))
                }
            }
        }
        let now = CACurrentMediaTime()
        if sawLocal {
            if localVol > 0 {
                lastSDKLocalReportAt = now
                lastSDKLocalVAD = localVad
            }
            let hasRawPCM = (now - lastRawMicFrameAt) < 0.5
            if !hasRawPCM && (localVol > 0 || transmitting) {
                let db = localVol <= 0 ? -100 : max(-70, min(0, Int(20.0 * log10(Double(localVol) / 255.0))))
                updateLocalGate(clampedDB: db, linear: localVol, vad: localVad)
            }
        }
        if sawRemote || !sawLocal {
            if speakingUsers != nextSpeaking {
                speakingUsers = nextSpeaking
                changed()
            }
        }
    }

    // MARK: - Raw PCM Mic Metering (AgoraAudioFrameDelegate + TRTCAudioFrameDelegate)

    private static func computePCMLevel(bytes: UnsafeRawPointer, sampleCount: Int) -> (db: Int, linear: Int) {
        guard sampleCount > 0 else { return (-100, 0) }
        var sumSq: Double = 0
        for i in 0..<sampleCount {
            let sample = bytes.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
            let s = Double(sample) / 32768.0
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Double(sampleCount))
        guard rms > 1e-6 else { return (-100, 0) }
        let db = max(-100, min(0, Int((20.0 * log10(rms)).rounded())))
        let linear = min(255, Int((rms * 255.0).rounded()))
        return (db, linear)
    }

    private func ingestRawMicFrame(db: Int, linear: Int, provider: RTCProvider) {
        micMeterLock.lock()
        if db > rawMicPeakDB { rawMicPeakDB = db }
        if linear > rawMicPeakLinear { rawMicPeakLinear = linear }
        rawMicFrameCount += 1
        guard rawMicFrameCount >= 4 else {
            micMeterLock.unlock()
            return
        }
        let peakDB = rawMicPeakDB
        let peakLinear = rawMicPeakLinear
        rawMicPeakDB = -100
        rawMicPeakLinear = 0
        rawMicFrameCount = 0
        micMeterLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeProvider == provider, self.micActive else { return }
            let now = CACurrentMediaTime()
            self.lastRawMicFrameAt = now
            let sdkVadLive = (now - self.lastSDKLocalReportAt) < 0.6
            let vad = sdkVadLive ? self.lastSDKLocalVAD : (peakDB >= Int(self.gateThresholdDB))
            self.updateLocalGate(clampedDB: peakDB, linear: peakLinear, vad: vad)
        }
    }

    func getObservedAudioFramePosition() -> AgoraAudioFramePosition { .record }

    func getRecordAudioParams() -> AgoraAudioParams {
        let params = AgoraAudioParams()
        params.sampleRate = 48000
        params.channel = 1
        params.mode = .readOnly
        params.samplesPerCall = 960
        return params
    }

    func getPlaybackAudioParams() -> AgoraAudioParams { AgoraAudioParams() }
    func getMixedAudioParams() -> AgoraAudioParams { AgoraAudioParams() }
    func getEarMonitoringAudioParams() -> AgoraAudioParams { AgoraAudioParams() }

    func onRecordAudioFrame(_ frame: AgoraAudioFrame, channelId: String) -> Bool {
        guard let buffer = frame.buffer, frame.bytesPerSample == 2 else { return true }
        let count = frame.samplesPerChannel * frame.channels
        guard count > 0 else { return true }
        let (db, linear) = Self.computePCMLevel(bytes: buffer, sampleCount: count)
        ingestRawMicFrame(db: db, linear: linear, provider: .agora)
        return true
    }

    func onPlaybackAudioFrame(_ frame: AgoraAudioFrame, channelId: String) -> Bool { true }
    func onMixedAudioFrame(_ frame: AgoraAudioFrame, channelId: String) -> Bool { true }
    func onPlaybackAudioFrame(beforeMixing frame: AgoraAudioFrame, channelId: String, uid: UInt) -> Bool { true }
    func onEarMonitoringAudioFrame(_ frame: AgoraAudioFrame) -> Bool { true }

    func onCapturedAudioFrame(_ frame: TRTCAudioFrame) {
        let pcmData: Data? = frame.data
        guard let data = pcmData, data.count >= 2 else { return }
        let sampleCount = data.count / MemoryLayout<Int16>.size
        let (db, linear) = data.withUnsafeBytes { raw -> (Int, Int) in
            guard let base = raw.baseAddress else { return (-100, 0) }
            return Self.computePCMLevel(bytes: base, sampleCount: sampleCount)
        }
        ingestRawMicFrame(db: db, linear: linear, provider: .trtc)
    }

    // MARK: - TRTC Handlers (called on main queue from TRTCDelegateProxy)

    fileprivate func handleTRTCEnterRoom(token: UUID, result: Int) {
        guard sessionToken == token, activeProvider == .trtc else { return }
        if result > 0 {
            applyTRTCOopzAudioProcessing()
            joined()
        } else {
            failed(result < 0 ? result : -1000, "Oopz TRTC 入房失败（\(result)）")
        }
    }

    fileprivate func handleTRTCError(token: UUID, code: Int, errMsg: String?) {
        guard sessionToken == token, activeProvider == .trtc else { return }
        if code == -3320 || code == -100018 || code < -3000 {
            failed(code, errMsg ?? "Oopz TRTC 错误（\(code)）")
        }
    }

    fileprivate func handleTRTCExitRoom(token: UUID, reason: Int) {
        guard sessionToken == token, activeProvider == .trtc else { return }
        if reason != 0 {
            failed(-1001, "Oopz TRTC 房间已退出（\(reason)）")
        }
    }

    fileprivate func handleTRTCSubStreamAvailable(token: UUID, userId: String, available: Bool) {
        guard sessionToken == token, activeProvider == .trtc else { return }
        if available {
            screens[userId] = userId
            if trtcActiveSubWatchUser == userId, let trtcCloud = trtcCloud {
                trtcCloud.muteRemoteVideoStream(userId, streamType: .sub, mute: false)
                let rp = TRTCRenderParams()
                rp.fillMode = fillScreen ? .fill : .fit
                rp.rotation = ._0
                trtcCloud.setRemoteRenderParams(userId, streamType: .sub, params: rp)
                trtcCloud.startRemoteView(userId, streamType: .sub, view: surface)
                trtcSubViewStarted = true
            }
        } else {
            screens.removeValue(forKey: userId)
            if trtcActiveSubWatchUser == userId {
                select(nil)
            }
        }
        changed()
    }

    fileprivate func handleTRTCFirstVideoFrame(token: UUID, userId: String) {
        guard sessionToken == token, activeProvider == .trtc else { return }
        if trtcActiveSubWatchUser == userId {
            firstFrameTimer?.cancel()
            firstFrameTimer = nil
            if videoStatusText != nil {
                videoStatusText = nil
                changed()
            }
        }
    }

    fileprivate func handleTRTCRemoteUserLeave(token: UUID, userId: String) {
        guard sessionToken == token, activeProvider == .trtc else { return }
        speakingUsers.remove(userId)
        screens.removeValue(forKey: userId)
        if trtcActiveSubWatchUser == userId {
            select(nil)
        }
        changed()
    }

    fileprivate func handleTRTCVoiceVolume(token: UUID, volumes: [(userId: String, volume: Int)]) {
        guard sessionToken == token, activeProvider == .trtc else { return }
        var nextSpeaking = Set<String>()
        var localVol = 0
        for item in volumes {
            if item.userId.isEmpty || item.userId == trtcLocalUser {
                localVol = item.volume
            } else if item.volume >= 10 {
                nextSpeaking.insert(item.userId)
            }
        }
        let now = CACurrentMediaTime()
        let hasRawPCM = (now - lastRawMicFrameAt) < 0.5
        if !hasRawPCM {
            let db = localVol <= 0 ? -100 : max(-70, min(0, Int(20.0 * log10(Double(localVol) / 100.0))))
            updateLocalGate(clampedDB: db, linear: localVol * 255 / 100, vad: localVol >= 8)
        }
        if speakingUsers != nextSpeaking {
            speakingUsers = nextSpeaking
            changed()
        }
    }
}
