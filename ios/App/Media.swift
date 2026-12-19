import UIKit
import VolcEngineRTC

// All mutations and UI notifications run on the main queue. A callback queued by
// a previous room must never attach a stream to the next room's canvas.
final class Media: NSObject, ByteRTCRoomDelegate, ByteRTCEngineDelegate {
    private var engine: ByteRTCEngine?
    private var room: ByteRTCRoom?
    private var voiceTracks: [String: String] = [:]
    private var screenAudio: [String: String] = [:]
    private(set) var screens: [String: String] = [:] // video stream ID -> publisher
    private(set) var selected: String?
    private(set) var fillScreen = false
    private var subscribedAudio = Set<String>()
    var sharedSound = true
    let surface = UIView()
    private var firstFrameTimer: DispatchWorkItem?
    private var freezeTimer: DispatchWorkItem?
    private var voiceVolume = UserDefaults.standard.object(forKey: "voiceVolume") as? Double ?? 100
    private var shareVolume = UserDefaults.standard.object(forKey: "shareVolume") as? Double ?? 100

    func volume(screen: Bool) -> Double { screen ? shareVolume : voiceVolume }

    func changeVolume(screen: Bool, value: Double) {
        if screen { shareVolume = value } else { voiceVolume = value }
        UserDefaults.standard.set(value, forKey: screen ? "shareVolume" : "voiceVolume")
        for stream in subscribedAudio where (screenAudio[stream] != nil) == screen {
            applyVolume(stream)
        }
        changed()
    }

    private func applyVolume(_ stream: String) {
        let level = volume(screen: screenAudio[stream] != nil)
        _ = engine?.setRemoteAudioPlaybackVolume(stream, volume: Int32(level))
    }

    func rtcEngine(_ engine: ByteRTCEngine, onFirstRemoteVideoFrameRendered streamId: String,
                   info: ByteRTCStreamInfo, withFrameInfo frameInfo: ByteRTCVideoFrameInfo) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine === engine, self.selected == streamId else { return }
            self.firstFrameTimer?.cancel()
            self.firstFrameTimer = nil
        }
    }
    func rtcEngine(_ engine: ByteRTCEngine, onRemoteVideoStateChanged streamId: String,
                   info: ByteRTCStreamInfo, withVideoState state: ByteRTCRemoteVideoState,
                   withVideoStateReason reason: ByteRTCRemoteVideoStateChangeReason) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.engine === engine, self.selected == streamId else { return }
            if state.rawValue == 2 {
                self.freezeTimer?.cancel()
                self.freezeTimer = nil
            } else if (state.rawValue == 3 || state.rawValue == 4),
                      self.freezeTimer == nil, self.firstFrameTimer == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.selected == streamId else { return }
                    self.select(streamId, retry: true)
                }
                self.freezeTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
            }
        }
    }

    var changed: () -> Void = {}
    var joined: () -> Void = {}
    var micStopped: () -> Void = {}
    var failed: (Int, String) -> Void = { _, _ in }
    var warning: (String) -> Void = { _ in }

    func connect(_ c: Credentials, invisible: Bool) throws {
        if engine != nil || room != nil { disconnect() }
        let config = ByteRTCEngineConfig()
        config.appID = c.app_id
        config.parameters = [:]
        engine = ByteRTCEngine.createRTCEngine(config, delegate: self)
        guard let engine, let target = engine.createRTCRoom(c.channel_id) else {
            throw VoiceError("无法创建 RTC 房间")
        }
        room = target
        target.delegate = self
        let user = ByteRTCUserInfo()
        user.userId = c.user_id
        let settings = ByteRTCRoomConfig()
        settings.isPublishAudio = false
        settings.isPublishVideo = false
        settings.isAutoSubscribeAudio = false
        settings.isAutoSubscribeVideo = false
        surface.backgroundColor = .black
        let status = target.joinRoom(c.token, userInfo: user, userVisibility: !invisible, roomConfig: settings)
        guard status == 0 else { throw VoiceError("RTC 入房失败（\(status)）") }
    }

    func becomeVisible() throws {
        guard room?.setUserVisibility(true) == 0 else { throw VoiceError("频道未允许切换到发言状态") }
    }

    func microphone(_ enabled: Bool) throws {
        guard let room, let engine else { throw VoiceError("语音已断开") }
        if enabled {
            guard engine.startAudioCapture() == 0 else { throw VoiceError("无法启动麦克风") }
            guard room.publishStreamAudio(true) == 0 else {
                _ = engine.stopAudioCapture()
                throw VoiceError("频道未接受语音发布")
            }
        } else {
            let published = room.publishStreamAudio(false)
            let stopped = engine.stopAudioCapture()
            guard stopped == 0 || published == 0 else { throw VoiceError("关闭麦克风失败，请退出频道") }
        }
    }

    func setMuted(_ muted: Bool) throws {
        guard engine?.setPlaybackVolume(muted ? 0 : 100) == 0 else { throw VoiceError("播放音量设置失败") }
    }

    func setFillScreen(_ fill: Bool) {
        guard fillScreen != fill else { return }
        fillScreen = fill
        if let stream = selected, let engine {
            let canvas = ByteRTCVideoCanvas()
            canvas.view = surface
            canvas.renderMode = fill ? .hidden : .fit
            _ = engine.setRemoteVideoCanvas(stream, withCanvas: canvas)
        }
        changed()
    }

    func select(_ stream: String?, retry: Bool = false) {
        firstFrameTimer?.cancel()
        firstFrameTimer = nil
        freezeTimer?.cancel()
        freezeTimer = nil
        guard let room, let engine else { return }
        if let old = selected {
            _ = engine.setRemoteVideoCanvas(old, withCanvas: nil)
            _ = room.subscribeStreamVideo(old, subscribe: false)
        }
        selected = nil
        if let stream, screens[stream] != nil {
            let canvas = ByteRTCVideoCanvas()
            canvas.view = surface
            canvas.renderMode = fillScreen ? .hidden : .fit
            if engine.setRemoteVideoCanvas(stream, withCanvas: canvas) == 0 &&
                room.subscribeStreamVideo(stream, subscribe: true) == 0 {
                selected = stream
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, self.selected == stream else { return }
                    if retry {
                        self.warning("尚未收到共享画面，请检查网络或重新订阅")
                    } else { self.select(stream, retry: true) }
                }
                firstFrameTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timer)
            } else {
                _ = engine.setRemoteVideoCanvas(stream, withCanvas: nil)
                warning("共享画面订阅失败，请重新选择")
            }
        }
        syncAudio()
        changed()
    }

    func syncAudio() {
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
    }

    func disconnect() {
        room?.delegate = nil
        select(nil)
        _ = engine?.stopAudioCapture()
        _ = room?.leave()
        room?.destroy()
        room = nil
        if engine != nil { ByteRTCEngine.destroyRTCEngine() }
        engine = nil
        voiceTracks.removeAll()
        subscribedAudio.removeAll()
        screenAudio.removeAll()
        screens.removeAll()
        sharedSound = true
        fillScreen = false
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
                media.syncAudio()
                media.joined()
            } else if state < 0 {
                media.failed(state, "RTC 连接已结束（\(state)）")
            }
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onUserPublishStreamVideo id: String,
                 info: ByteRTCStreamInfo, isPublish: Bool) {
        guard info.isScreen || info.streamIndex == 1 else { return }
        let publisher = info.userId
        receive(rtcRoom) { media in
            if isPublish { media.screens[id] = publisher }
            else {
                media.screens.removeValue(forKey: id)
                if media.selected == id { media.select(nil) }
            }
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

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onAudioPublishStateChanged streamId: String,
                 info: ByteRTCStreamInfo, state: ByteRTCPublishState, reason: ByteRTCPublishStateChangeReason) {
        guard state.rawValue == 1, reason.rawValue >= 2 else { return }
        receive(rtcRoom) { media in
            _ = media.engine?.stopAudioCapture()
            media.micStopped()
            media.warning("频道停止了麦克风发布（\(reason.rawValue)）")
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onVideoSubscribeStateChanged streamId: String,
                 info: ByteRTCStreamInfo, state: ByteRTCSubscribeState, reason: ByteRTCSubscribeStateChangeReason) {
        guard state.rawValue == 1, reason.rawValue >= 4 else { return }
        receive(rtcRoom) { media in
            guard media.selected == streamId else { return }
            media.select(nil)
            media.warning("共享画面订阅失败（\(reason.rawValue)）")
        }
    }

    func rtcRoom(_ rtcRoom: ByteRTCRoom, onAudioSubscribeStateChanged streamId: String,
                 info: ByteRTCStreamInfo, state: ByteRTCSubscribeState, reason: ByteRTCSubscribeStateChangeReason) {
        guard state.rawValue == 1, reason.rawValue >= 4 else { return }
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
            if let id = media.selected, media.screens[id] == nil { media.select(nil) }
            media.syncAudio()
            media.changed()
        }
    }
}
