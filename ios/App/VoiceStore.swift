import AVFAudio
import SwiftUI

@MainActor
final class VoiceStore: ObservableObject {
    enum Phase { case idle, connecting, listening, leaving }

    struct Favorite: Codable, Identifiable {
        let roomID, channelID, name: String
        var id: String { roomID + "/" + channelID }
    }

    struct PendingStealthJoin: Identifiable {
        let id = UUID()
        let room: VoiceRoom
        let channel: VoiceChannel
        let publisher: String?
    }

    private static let rtcAuthErrors: Set<Int> = [-1000, -1009, -1010, -1025, -1026]

    @Published var remember = false {
        didSet {
            if !remember && !TicketStore.remove("cookie") { error = "钥匙串删除失败，请重试" }
            if remember && didLoadRooms { saveLogin() }
        }
    }
    @Published var cookie = "" {
        didSet {
            guard cookie != oldValue else { return }
            if remember && !TicketStore.remove("cookie") { error = "无法清除旧登录信息" }
            rooms = []
            channels = []
            room = nil
            favorites = []
            didLoadRooms = false
            refreshLocalTickets()
        }
    }
    @Published private(set) var didLoadRooms = false
    @Published private(set) var rooms = [VoiceRoom]()
    @Published private(set) var channels = [VoiceChannel]()
    @Published private(set) var room: VoiceRoom?
    @Published private(set) var channel: VoiceChannel?
    @Published private(set) var loading = false
    @Published private(set) var phase: Phase = .idle
    @Published var joinInvisible = true
    @Published private(set) var invisible = true
    @Published private(set) var signalingInChannel = false
    @Published private(set) var mic = false
    @Published private(set) var micPending = false
    @Published private(set) var muted = false
    @Published var error: String?
    @Published var notice: String?
    @Published var pendingStealthJoin: PendingStealthJoin?
    @Published var remoteURL = UserDefaults.standard.string(forKey: "remoteURL") ?? "" {
        didSet { UserDefaults.standard.set(remoteURL, forKey: "remoteURL") }
    }
    @Published var apiKey = TicketStore.read("remoteKey").flatMap { String(data: $0, encoding: .utf8) } ?? "" {
        didSet { TicketStore.save(Data(apiKey.utf8), id: "remoteKey") }
    }
    @Published private(set) var localTickets = [Ticket]()
    @Published private(set) var remoteStatus: RemoteServerStatus?
    @Published private(set) var remoteError: String?
    @Published private(set) var remoteBusy = false
    @Published private(set) var prefetchingChannelID: String?
    @Published private(set) var favorites = [Favorite]()
    @Published private(set) var rosterStale = false
    @Published private(set) var reconnecting = false
    @Published private(set) var requestedPublisher: String?

    var tokenSource: String? { credentials?.source }
    var credentialRemainingText: String? {
        guard let expireAt = credentials?.expireAt else { return nil }
        return TicketResolver.formatRemaining(max(0, Int(expireAt.timeIntervalSinceNow)))
    }
    var visibilitySummary: String {
        if !signalingInChannel && invisible { return "完全隐身 · 黑盒不显示 · RTC 隐藏" }
        if !signalingInChannel { return "仅语音连接 · 黑盒不显示 · RTC 可见" }
        if invisible { return "黑盒可见 · RTC 隐藏" }
        return "普通模式 · 黑盒与 RTC 均可见"
    }
    var currentUserID: String {
        cookie.components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("user_heybox_id=") }
            .map { String($0.dropFirst("user_heybox_id=".count)) } ?? ""
    }
    var hasRemoteConfigured: Bool {
        !remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    let media = Media()
    let playback = PlaybackControls()
    let picture = SharePicture()

    private var credentials: Credentials?
    private var connectionID: UUID?
    private var joinedRoomID: String?
    private var usedCache = false
    private var didAutoReconnect = false
    private var signalMonitor: Task<Void, Never>?
    private var credentialWatcher: Task<Void, Never>?
    private var waitingForSignal = false
    private var timeout: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var refreshing = false
    private var lastRefresh = Date.distantPast

    private var favoritesKey: String? {
        let uid = currentUserID
        return uid.isEmpty ? nil : "favorites.user_heybox_id=" + uid
    }

    func cachedRemainingSeconds(roomID: String, channelID: String) -> Int? {
        var best: Int?
        if let local = localTickets.first(where: { $0.room_id == roomID && $0.channel_id == channelID }),
           local.remainingSeconds > 60 {
            best = local.remainingSeconds
        }
        if let remote = remoteStatus?.credentials?.first(where: {
            $0.room_id == roomID && $0.channel_id == channelID && $0.valid && $0.remaining_seconds > 60
        }) {
            best = max(best ?? 0, remote.remaining_seconds)
        }
        return best
    }

    func hasCachedCredential(roomID: String, channelID: String) -> Bool {
        cachedRemainingSeconds(roomID: roomID, channelID: channelID) != nil
    }

    func isRemoteScheduled(roomID: String, channelID: String) -> Bool {
        remoteStatus?.channels?.contains { $0.room_id == roomID && $0.channel_id == channelID } == true
    }

    func refreshLocalTickets() {
        localTickets = TicketStore.allTickets(user: currentUserID)
    }

    func refreshRemoteStatus() async {
        refreshLocalTickets()
        guard hasRemoteConfigured else {
            remoteStatus = nil
            remoteError = nil
            return
        }
        remoteBusy = true
        defer { remoteBusy = false }
        do {
            remoteStatus = try await TicketResolver.fetchRemoteStatus(address: remoteURL, key: apiKey)
            remoteError = nil
        } catch {
            remoteStatus = nil
            remoteError = error.localizedDescription
        }
    }

    func syncCookieToRemote() async {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasRemoteConfigured else { error = "请先填写远端服务器地址"; return }
        guard !trimmed.isEmpty, !currentUserID.isEmpty else { error = "请先输入包含 user_heybox_id 的 Cookie"; return }
        remoteBusy = true
        defer { remoteBusy = false }
        do {
            try await TicketResolver.syncCookie(address: remoteURL, key: apiKey, cookie: trimmed)
            notice = "Cookie 已同步到远端凭据服务"
            await refreshRemoteStatus()
        } catch {
            self.error = "同步 Cookie 失败：" + error.localizedDescription
        }
    }

    func triggerRemoteRefresh() async {
        guard hasRemoteConfigured else { error = "请先填写远端服务器地址"; return }
        remoteBusy = true
        defer { remoteBusy = false }
        do {
            try await TicketResolver.triggerRemoteRefresh(address: remoteURL, key: apiKey)
            notice = "已触发远端安全检测（仅无人频道会刷新）"
            try? await Task.sleep(for: .milliseconds(700))
            await refreshRemoteStatus()
        } catch {
            self.error = "触发远端检测失败：" + error.localizedDescription
        }
    }

    func toggleRemoteSchedule(room: VoiceRoom, channel: VoiceChannel) async {
        guard hasRemoteConfigured else { error = "请先填写远端服务器地址"; return }
        let include = !isRemoteScheduled(roomID: room.id, channelID: channel.id)
        remoteBusy = true
        defer { remoteBusy = false }
        do {
            let target = RemoteChannelTarget(room_id: room.id, channel_id: channel.id, label: "\(room.name) / \(channel.name)")
            try await TicketResolver.setRemoteChannel(address: remoteURL, key: apiKey, target: target, include: include)
            notice = include ? "已加入远端无人定时刷新" : "已从远端定时刷新移除"
            await refreshRemoteStatus()
        } catch {
            self.error = "更新远端定时频道失败：" + error.localizedDescription
        }
    }

    func clearLocalTickets() {
        TicketStore.clearTickets(user: currentUserID)
        refreshLocalTickets()
        notice = "已清空本机凭据缓存"
    }

    func prefetchCredential(for target: VoiceChannel) async {
        guard let room, !loading, phase == .idle, prefetchingChannelID == nil else { return }
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { error = "请先输入账号 Cookie"; return }
        prefetchingChannelID = target.id
        defer { prefetchingChannelID = nil }
        do {
            let cred = try await Signal.acquire(room: room.id, channel: target.id, cookie: trimmed, requireEmpty: true)
            TicketResolver.storeLive(cred, room: room.id)
            refreshLocalTickets()
            notice = "「\(target.name)」凭据已缓存（11.5 小时内可零痕迹隐身进入）"
        } catch {
            self.error = error.localizedDescription
        }
    }

    func prefetchEmptyChannels() async {
        guard let room, !loading, phase == .idle, prefetchingChannelID == nil else { return }
        let targets = channels.filter { $0.count == 0 && !hasCachedCredential(roomID: room.id, channelID: $0.id) }
        guard !targets.isEmpty else {
            notice = "当前没有需要预取的无人频道"
            return
        }
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        var succeeded = 0
        for target in targets {
            prefetchingChannelID = target.id
            do {
                let cred = try await Signal.acquire(room: room.id, channel: target.id, cookie: trimmed, requireEmpty: true)
                TicketResolver.storeLive(cred, room: room.id)
                succeeded += 1
                refreshLocalTickets()
            } catch {
                self.error = "「\(target.name)」" + error.localizedDescription
                break
            }
        }
        prefetchingChannelID = nil
        if succeeded > 0 {
            notice = "已预取 \(succeeded) 个无人频道的隐身凭据"
        }
    }

    func toggleFavorite(_ target: VoiceChannel) {
        guard let room, let favoritesKey else { return }
        let item = Favorite(roomID: room.id, channelID: target.id, name: target.name)
        if let index = favorites.firstIndex(where: { $0.id == item.id }) {
            favorites.remove(at: index)
        } else { favorites.append(item) }
        UserDefaults.standard.set(try? JSONEncoder().encode(favorites), forKey: favoritesKey)
    }

    func openFavorite(_ item: Favorite) async {
        guard let choice = rooms.first(where: { $0.id == item.roomID }), phase == .idle, !loading else { return }
        await open(choice)
        guard room?.id == choice.id, let target = channels.first(where: { $0.id == item.channelID }) else {
            if error == nil { error = "收藏的频道暂不可用" }
            return
        }
        await join(target)
    }

    private func saveLogin() {
        if remember && !TicketStore.save(Data(cookie.utf8), id: "cookie") { error = "钥匙串保存失败" }
    }

    func restoreLogin() async {
        guard cookie.isEmpty, let data = TicketStore.read("cookie"), let saved = String(data: data, encoding: .utf8) else { return }
        cookie = saved
        remember = true
        await discover()
    }

    func refreshRoster(includeRooms: Bool, notification: Bool = false) async {
        if notification && Date().timeIntervalSince(lastRefresh) < 4 { return }
        guard !refreshing, !loading, didLoadRooms, phase == .idle || phase == .listening else { return }
        lastRefresh = Date()
        refreshing = true
        defer { refreshing = false }
        let account = cookie
        let selection = room?.id
        let connID = connectionID
        do {
            if let selection {
                let updated = try await Signal.channels(in: selection, cookie: account.trimmingCharacters(in: .whitespacesAndNewlines))
                guard cookie == account, room?.id == selection, !loading, connectionID == connID else { return }
                channels = updated
                if let current = channel {
                    if let match = updated.first(where: { $0.id == current.id }) { channel = match }
                    else { rosterStale = true; return }
                }
                rosterStale = false
            }
            if includeRooms {
                let updated = try await Signal.rooms(cookie: account.trimmingCharacters(in: .whitespacesAndNewlines))
                if cookie == account && !loading { rooms = updated }
            }
        } catch {
            if cookie == account && room?.id == selection { rosterStale = true }
        }
    }

    init() {
        picture.failure = { [weak self] in self?.error = $0 }
        media.micStopped = { [weak self] in self?.mic = false }
        media.changed = { [weak self] in
            if self?.media.selected == nil { self?.picture.stop() }
            self?.watchRequestedScreen()
            self?.objectWillChange.send()
        }
        media.warning = { [weak self] in self?.error = $0 }
        media.joined = { [weak self] in
            guard let self, self.phase == .connecting else { return }
            self.timeout?.cancel()
            self.timeout = nil
            self.phase = .listening
            self.didAutoReconnect = false
            if !self.signalingInChannel, let tempSession = self.credentials?.session_id, !tempSession.isEmpty {
                // exit_channel was already sent right after enter_channel; close the temp socket now that RTC joined.
                self.credentials?.session_id = ""
                Task { await Signal.leave(tempSession) }
            }
            if self.signalingInChannel, let activeSession = self.credentials?.session_id, !activeSession.isEmpty {
                self.startSignalMonitor(sessionID: activeSession)
            } else {
                self.startCredentialWatcher()
            }
            self.watchRequestedScreen()
            self.startPlaybackControls()
            Task { await self.refreshRoster(includeRooms: false) }
        }
        media.failed = { [weak self] code, message in
            guard let self, let connID = self.connectionID else { return }
            if self.usedCache && Self.rtcAuthErrors.contains(code) {
                let user = self.currentUserID
                let roomID = self.joinedRoomID ?? ""
                let channelID = self.channel?.id ?? ""
                let addr = self.remoteURL
                let key = self.apiKey
                TicketStore.removeTicket(user: user, room: roomID, channel: channelID)
                self.refreshLocalTickets()
                self.error = "缓存凭据已失效（RTC \(code)），已自动清除缓存。请重新加入以获取新凭据。"
                Task {
                    guard self.connectionID == connID else { return }
                    await self.leave()
                    await TicketResolver.deleteRemoteCredential(address: addr, key: key, user: user, room: roomID, channel: channelID)
                    if self.hasRemoteConfigured { await self.refreshRemoteStatus() }
                }
                return
            }
            if self.phase == .listening && !self.didAutoReconnect && !Self.rtcAuthErrors.contains(code) {
                self.didAutoReconnect = true
                self.scheduleReconnect()
                return
            }
            self.error = message
            Task {
                guard self.connectionID == connID else { return }
                await self.leave()
            }
        }
    }

    func discover() async {
        guard !loading, phase == .idle else { return }
        loading = true
        defer { loading = false }
        rooms = []
        room = nil
        channels = []
        didLoadRooms = false
        do {
            rooms = try await Signal.rooms(cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
            didLoadRooms = true
            saveLogin()
            favorites = []
            if let favoritesKey, let data = UserDefaults.standard.data(forKey: favoritesKey) {
                favorites = (try? JSONDecoder().decode([Favorite].self, from: data)) ?? []
            }
            refreshLocalTickets()
            if hasRemoteConfigured {
                Task { await self.refreshRemoteStatus() }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func open(_ choice: VoiceRoom) async {
        guard !loading, phase == .idle else { return }
        loading = true
        defer { loading = false }
        rosterStale = false
        room = choice
        channels = []
        refreshLocalTickets()
        do {
            channels = try await Signal.channels(in: choice.id, cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func watchRequestedScreen() {
        guard phase == .listening, let publisher = requestedPublisher,
              let stream = media.screens.first(where: { $0.value == publisher })?.key else { return }
        requestedPublisher = nil
        media.select(stream)
    }

    func selectScreen(_ stream: String?) {
        requestedPublisher = nil
        media.select(stream)
    }

    func confirmPendingStealthJoin() async {
        guard let pending = pendingStealthJoin else { return }
        pendingStealthJoin = nil
        if room?.id != pending.room.id {
            room = pending.room
        }
        await join(pending.channel, watching: pending.publisher, allowLiveAcquire: true)
    }

    func join(_ target: VoiceChannel, watching publisher: String? = nil, allowLiveAcquire: Bool = false) async {
        guard let room, !loading, phase == .idle else { return }
        let stealth = joinInvisible
        let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = currentUserID

        phase = .connecting
        requestedPublisher = publisher
        channel = target
        joinedRoomID = room.id
        invisible = stealth
        signalingInChannel = !stealth
        usedCache = false
        waitingForSignal = true
        let connID = UUID()
        connectionID = connID

        do {
            let resolved: Credentials
            if stealth {
                if let cached = await TicketResolver.cached(user: user, room: room.id, channel: target.id,
                                                            address: remoteURL, key: apiKey) {
                    guard phase == .connecting, connectionID == connID else { throw CancellationError() }
                    usedCache = true
                    signalingInChannel = false
                    resolved = cached
                    refreshLocalTickets()
                } else {
                    guard phase == .connecting, connectionID == connID else { throw CancellationError() }
                    if target.count > 0 && !allowLiveAcquire {
                        waitingForSignal = false
                        connectionID = nil
                        channel = nil
                        joinedRoomID = nil
                        requestedPublisher = nil
                        phase = .idle
                        pendingStealthJoin = PendingStealthJoin(room: room, channel: target, publisher: publisher)
                        return
                    }
                    var live = try await Signal.join(room: room.id, channel: target.id, cookie: trimmedCookie, rtcOnly: true)
                    let exp = TicketResolver.storeLive(live, room: room.id)
                    live.source = "短暂取票 · 已退信令"
                    live.expireAt = exp
                    signalingInChannel = false
                    resolved = live
                    refreshLocalTickets()
                }
            } else {
                var live = try await Signal.join(room: room.id, channel: target.id, cookie: trimmedCookie, rtcOnly: false)
                let exp = TicketResolver.storeLive(live, room: room.id)
                live.source = "本机实时 · 信令在线"
                live.expireAt = exp
                signalingInChannel = true
                resolved = live
                refreshLocalTickets()
            }

            waitingForSignal = false
            credentials = resolved
            guard phase == .connecting, connectionID == connID else {
                await finishLeaving()
                return
            }
            try media.connect(resolved, invisible: invisible)
            timeout = Task {
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard phase == .connecting, connectionID == connID else { return }
                error = "等待 RTC 入房确认超时"
                await leave()
            }
        } catch {
            waitingForSignal = false
            if phase == .connecting && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
            phase = .leaving
            await finishLeaving()
        }
    }

    private func startSignalMonitor(sessionID: String) {
        signalMonitor?.cancel()
        signalMonitor = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                let active = await Signal.active(sessionID)
                guard credentials?.session_id == sessionID else { return }
                if !active {
                    scheduleReconnect()
                    return
                }
                if await Signal.rosterChanged(sessionID), credentials?.session_id == sessionID {
                    Task { await self.refreshRoster(includeRooms: false, notification: true) }
                }
            }
        }
    }

    private func startCredentialWatcher() {
        credentialWatcher?.cancel()
        credentialWatcher = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard phase == .listening, !signalingInChannel,
                      let expireAt = credentials?.expireAt,
                      expireAt.timeIntervalSinceNow < 900,
                      hasRemoteConfigured,
                      let roomID = joinedRoomID, let channelID = channel?.id else { continue }
                if let fresh = await TicketResolver.fetchRemoteCredential(address: remoteURL, key: apiKey,
                                                                          user: currentUserID, room: roomID, channel: channelID),
                   let freshExp = fresh.expireDate, freshExp.timeIntervalSinceNow > 1800 {
                    TicketStore.saveTicket(fresh)
                    credentials?.expireAt = freshExp
                    refreshLocalTickets()
                    notice = "已从远端静默同步最新凭据"
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard let target = channel, phase == .listening else {
            error = "连接已断开，请重新进入"
            Task { await leave() }
            return
        }
        let publisher = media.selected.flatMap { media.screens[$0] } ?? requestedPublisher
        let wasMuted = muted
        let sound = media.sharedSound
        phase = .leaving
        reconnecting = true
        retryTask = Task {
            await finishLeaving()
            guard !Task.isCancelled else { return }
            phase = .connecting
            channel = target
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled, phase == .connecting else { return }
            phase = .idle
            reconnecting = false
            retryTask = nil
            media.sharedSound = sound
            await join(target, watching: publisher, allowLiveAcquire: true)
            if wasMuted && credentials != nil {
                do { try media.setMuted(true); muted = true }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    func leave() async {
        retryTask?.cancel()
        retryTask = nil
        reconnecting = false
        guard phase != .idle, phase != .leaving else { return }
        phase = .leaving
        // join() releases a late signalling session before allowing another join.
        if waitingForSignal { return }
        await finishLeaving()
    }

    private func finishLeaving() async {
        signalMonitor?.cancel()
        signalMonitor = nil
        credentialWatcher?.cancel()
        credentialWatcher = nil
        timeout?.cancel()
        timeout = nil
        connectionID = nil
        requestedPublisher = nil
        stopPlaybackControls()
        media.disconnect()
        mic = false
        micPending = false
        muted = false
        usedCache = false
        signalingInChannel = false
        let session = credentials?.session_id
        credentials = nil
        if let session, !session.isEmpty { await Signal.leave(session) }
        channel = nil
        joinedRoomID = nil
        phase = .idle
    }

    func toggleMic() async {
        guard phase == .listening, !micPending, let connID = connectionID else { return }
        micPending = true
        defer { if connectionID == connID { micPending = false } }
        if !mic {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard phase == .listening, connectionID == connID else { return }
            guard granted else { error = "请在系统设置中允许 VoiceDesk 使用麦克风"; return }
        }
        do {
            if !mic && invisible {
                try media.becomeVisible()
                invisible = false
            }
            try media.microphone(!mic)
            mic.toggle()
        } catch { self.error = error.localizedDescription }
    }

    private func startPlaybackControls() {
        playback.begin(title: channel?.name ?? "VoiceDesk") { [weak self] play in
            guard let self, self.phase == .listening, self.muted == play else { return }
            self.togglePlayback()
        }
        playback.update(muted: muted)
    }

    private func stopPlaybackControls() {
        picture.stop()
        playback.end()
    }

    func togglePlayback() {
        do {
            try media.setMuted(!muted)
            muted.toggle()
            playback.update(muted: muted)
        } catch { self.error = error.localizedDescription }
    }

    func label(for stream: String) -> String {
        let user = media.screens[stream] ?? stream
        if let nickname = channel?.members?.first(where: { $0.user_id == user })?.nickname,
           !nickname.isEmpty { return nickname }
        return user
    }
}
