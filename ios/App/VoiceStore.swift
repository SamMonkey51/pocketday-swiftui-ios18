import AVFAudio
import SwiftUI

@MainActor
final class VoiceStore: ObservableObject {
    enum Phase { case idle, connecting, listening, leaving }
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
    @Published private(set) var mic = false
    @Published private(set) var micPending = false
    @Published private(set) var muted = false
    @Published var error: String?
    @Published var remoteURL = UserDefaults.standard.string(forKey: "remoteURL") ?? "" {
        didSet { UserDefaults.standard.set(remoteURL, forKey: "remoteURL") }
    }
    @Published var apiKey = TicketStore.read("remoteKey").flatMap { String(data: $0, encoding: .utf8) } ?? "" {
        didSet { TicketStore.save(Data(apiKey.utf8), id: "remoteKey") }
    }
    var tokenSource: String? { credentials?.source }
    let media = Media()
    let playback = PlaybackControls()
    let picture = SharePicture()
    private var credentials: Credentials?
    private var signalMonitor: Task<Void, Never>?
    @Published private(set) var requestedPublisher: String?
    private var waitingForSignal = false
    private var timeout: Task<Void, Never>?

    struct Favorite: Codable, Identifiable {
        let roomID, channelID, name: String
        var id: String { roomID + "/" + channelID }
    }
    @Published private(set) var favorites = [Favorite]()
    @Published private(set) var rosterStale = false
    @Published private(set) var reconnecting = false
    private var retryTask: Task<Void, Never>?
    private var refreshing = false
    private var lastRefresh = Date.distantPast
    private var favoritesKey: String? {
        guard let id = cookie.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("user_heybox_id=") }) else { return nil }
        return "favorites." + id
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
        let session = credentials?.session_id
        do {
            if let selection {
                let updated = try await Signal.channels(in: selection, cookie: account.trimmingCharacters(in: .whitespacesAndNewlines))
                guard cookie == account, room?.id == selection, !loading, credentials?.session_id == session else { return }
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
            self.phase = .listening
            self.watchRequestedScreen()
            self.startPlaybackControls()
            Task { await self.refreshRoster(includeRooms: false) }
        }
        media.failed = { [weak self] message in
            guard let self, let session = self.credentials?.session_id else { return }
            self.error = message
            Task {
                guard self.credentials?.session_id == session else { return }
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
        }
        catch { self.error = error.localizedDescription }
    }

    func open(_ choice: VoiceRoom) async {
        guard !loading, phase == .idle else { return }
        loading = true
        defer { loading = false }
        rosterStale = false
        room = choice
        channels = []
        do { channels = try await Signal.channels(in: choice.id, cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines)) }
        catch { self.error = error.localizedDescription }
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

    func join(_ target: VoiceChannel, watching publisher: String? = nil) async {
        guard let room, !loading, phase == .idle else { return }
        phase = .connecting
        requestedPublisher = publisher
        channel = target
        invisible = joinInvisible
        waitingForSignal = true
        do {
            let user = cookie.components(separatedBy: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { $0.hasPrefix("user_heybox_id=") }
                .map { String($0.dropFirst("user_heybox_id=".count)) } ?? ""
            let candidate = invisible && !user.isEmpty
                ? await TicketResolver.cached(user: user, room: room.id, channel: target.id, address: remoteURL, key: apiKey)
                : nil
            guard phase == .connecting else { throw CancellationError() }
            let live = try await Signal.join(room: room.id, channel: target.id,
                                          cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
            let c = TicketResolver.select(candidate, live: live, room: room.id)
            waitingForSignal = false
            credentials = c
            guard phase == .connecting else {
                await finishLeaving()
                return
            }
            try media.connect(c, invisible: invisible)
            signalMonitor = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    let active = await Signal.active(c.session_id)
                    guard credentials?.session_id == c.session_id else { return }
                    if !active {
                        scheduleReconnect()
                        return
                    }
                    if await Signal.rosterChanged(c.session_id), credentials?.session_id == c.session_id {
                        Task { await self.refreshRoster(includeRooms: false, notification: true) }
                    }
                }
            }
            timeout = Task {
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard phase == .connecting else { return }
                error = "等待 RTC 入房确认超时"
                await leave()
            }
        } catch {
            waitingForSignal = false
            if phase == .connecting { self.error = error.localizedDescription }
            phase = .leaving
            await finishLeaving()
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
            await join(target, watching: publisher)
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
        timeout?.cancel()
        timeout = nil
        requestedPublisher = nil
        stopPlaybackControls()
        media.disconnect()
        mic = false
        micPending = false
        muted = false
        let session = credentials?.session_id
        credentials = nil
        if let session { await Signal.leave(session) }
        channel = nil
        phase = .idle
    }

    func toggleMic() async {
        guard phase == .listening, !micPending, let session = credentials?.session_id else { return }
        micPending = true
        defer { if credentials?.session_id == session { micPending = false } }
        if !mic {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard phase == .listening, credentials?.session_id == session else { return }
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
