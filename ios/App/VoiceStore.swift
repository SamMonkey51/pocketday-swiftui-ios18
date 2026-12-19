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

    struct CacheBadgeInfo {
        let remainingSeconds: Int
        let sourceLabel: String // "本机" or "远端"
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
            resetRemoteStatus()
            pendingStealthJoin = nil
            if remember && !TicketStore.remove("cookie") { error = "无法清除旧登录信息" }
            rooms = []
            channels = []
            room = nil
            favorites = []
            didLoadRooms = false
            loadSavedProfile()
            refreshLocalTickets()
        }
    }
    @Published private(set) var accountProfile: AccountProfile?
    @Published var activeCaptcha: CaptchaChallenge?
    @Published var showLoginSheet = false
    @Published private(set) var didLoadRooms = false
    @Published private(set) var rooms = [VoiceRoom]()
    @Published private(set) var channels = [VoiceChannel]()
    @Published private(set) var room: VoiceRoom?
    @Published private(set) var channel: VoiceChannel?
    @Published private(set) var loading = false
    @Published private(set) var phase: Phase = .idle
    @Published var showVoiceStage = false
    @Published var joinInvisible = UserDefaults.standard.object(forKey: "joinInvisible") as? Bool ?? true {
        didSet { UserDefaults.standard.set(joinInvisible, forKey: "joinInvisible") }
    }
    @Published var strictStealth = UserDefaults.standard.object(forKey: "strictStealth") as? Bool ?? true {
        didSet { UserDefaults.standard.set(strictStealth, forKey: "strictStealth") }
    }
    @Published private(set) var invisible = true
    @Published private(set) var signalingInChannel = false
    @Published private(set) var mic = false
    @Published private(set) var micPending = false
    @Published private(set) var muted = false
    @Published var error: String?
    @Published var notice: String?
    @Published var pendingStealthJoin: PendingStealthJoin?
    @Published var remoteURL = UserDefaults.standard.string(forKey: "remoteURL") ?? "" {
        didSet {
            if remoteURL != oldValue { resetRemoteStatus() }
            UserDefaults.standard.set(remoteURL, forKey: "remoteURL")
        }
    }
    @Published var apiKey = TicketStore.read("remoteKey").flatMap { String(data: $0, encoding: .utf8) } ?? "" {
        didSet {
            if apiKey != oldValue { resetRemoteStatus() }
            TicketStore.save(Data(apiKey.utf8), id: "remoteKey")
        }
    }
    @Published private(set) var localTickets = [Ticket]()
    @Published private(set) var remoteStatus: RemoteServerStatus?
    @Published private(set) var remoteError: String?
    @Published private(set) var remoteBusy = false
    @Published private(set) var resolvingChannelID: String?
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
        if !signalingInChannel && invisible { return "完全隐身 · 零黑盒信令 · RTC 隐藏" }
        if !signalingInChannel { return "仅语音连接 · 黑盒不显示 · RTC 可见" }
        if invisible { return "黑盒可见 · RTC 隐藏" }
        return "普通模式 · 黑盒与 RTC 均可见"
    }
    var shortStealthBadge: String {
        if !signalingInChannel && invisible { return "完全隐身" }
        if !signalingInChannel { return "仅语音" }
        return "普通在线"
    }
    var currentUserID: String {
        cookie.components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("user_heybox_id=") }
            .map { String($0.dropFirst("user_heybox_id=".count)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }
    var hasRemoteConfigured: Bool {
        !remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var activeRoomName: String {
        if let id = joinedRoomID, let match = rooms.first(where: { $0.id == id }) {
            return match.name
        }
        return room?.name ?? "语音频道"
    }

    func roomName(for roomID: String) -> String {
        rooms.first(where: { $0.id == roomID })?.name ?? "房间 \(roomID)"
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
    private var profileFetchingUID: String?

    private var favoritesKey: String? {
        let uid = currentUserID
        return uid.isEmpty ? nil : "favorites.user_heybox_id=" + uid
    }

    private func profileKey(for uid: String) -> String {
        "profile.user_heybox_id=" + uid
    }

    func loadSavedProfile() {
        let uid = currentUserID
        guard !uid.isEmpty else {
            accountProfile = nil
            return
        }
        if let data = UserDefaults.standard.data(forKey: profileKey(for: uid)),
           let saved = try? JSONDecoder().decode(AccountProfile.self, from: data),
           saved.user_id == uid {
            accountProfile = saved
        } else {
            accountProfile = AccountProfile(user_id: uid, nickname: "", avatar: nil)
        }
    }

    func saveProfile(_ profile: AccountProfile) {
        guard !profile.user_id.isEmpty else { return }
        let existing: AccountProfile?
        if accountProfile?.user_id == profile.user_id {
            existing = accountProfile
        } else if let data = UserDefaults.standard.data(forKey: profileKey(for: profile.user_id)),
                  let saved = try? JSONDecoder().decode(AccountProfile.self, from: data),
                  saved.user_id == profile.user_id {
            existing = saved
        } else {
            existing = nil
        }
        let cleanName = profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAvatar = profile.avatar?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mergedName = cleanName.isEmpty ? (existing?.nickname ?? "") : cleanName
        let mergedAvatar = (cleanAvatar ?? "").isEmpty ? existing?.avatar : cleanAvatar
        let merged = AccountProfile(user_id: profile.user_id, nickname: mergedName, avatar: mergedAvatar)
        if let data = try? JSONEncoder().encode(merged) {
            UserDefaults.standard.set(data, forKey: profileKey(for: merged.user_id))
        }
        if currentUserID == merged.user_id {
            accountProfile = merged
        }
    }

    private func absorbMemberProfile(from members: [VoiceChannel.Member]) {
        let uid = currentUserID
        guard !uid.isEmpty, let match = members.first(where: { $0.user_id == uid }) else { return }
        let name = match.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let avatar = match.avatar?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty || !(avatar ?? "").isEmpty {
            saveProfile(AccountProfile(user_id: uid, nickname: name, avatar: avatar))
        }
    }

    func requestCaptcha(appID: String) async -> CaptchaTicket? {
        if let existing = activeCaptcha {
            activeCaptcha = nil
            existing.finish(nil)
        }
        return await withCheckedContinuation { continuation in
            activeCaptcha = CaptchaChallenge(appID: appID) { [weak self] ticket in
                self?.activeCaptcha = nil
                continuation.resume(returning: ticket)
            }
        }
    }

    func applyNativeLogin(cookie newCookie: String, userID: String, nickname: String, avatar: String?, rememberLogin: Bool = true) async {
        let uid = userID.isEmpty ? (newCookie.components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("user_heybox_id=") }
            .map { String($0.dropFirst("user_heybox_id=".count)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "") : userID
        if !uid.isEmpty {
            saveProfile(AccountProfile(user_id: uid, nickname: nickname, avatar: avatar))
        }
        cookie = newCookie
        remember = rememberLogin
        if rememberLogin {
            _ = TicketStore.save(Data(newCookie.utf8), id: "cookie")
        }
        await discover()
        if didLoadRooms {
            notice = nickname.isEmpty ? "登录成功" : "登录成功：\(nickname)"
        }
    }

    func logoutAccount() {
        guard phase == .idle, !loading else { return }
        if let existing = activeCaptcha {
            activeCaptcha = nil
            existing.finish(nil)
        }
        showLoginSheet = false
        _ = TicketStore.remove("cookie")
        remember = false
        cookie = ""
        accountProfile = nil
        rooms = []
        channels = []
        room = nil
        favorites = []
        didLoadRooms = false
        notice = "已退出当前账号"
    }

    func refreshProfileIfNeeded() async {
        let uid = currentUserID
        let acc = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty, !acc.isEmpty else { return }
        absorbMemberProfile(from: rooms.flatMap { $0.members ?? [] })
        absorbMemberProfile(from: channels.flatMap { $0.members ?? [] })
        let needsName = (accountProfile?.nickname ?? "").isEmpty
        let needsAvatar = (accountProfile?.avatar ?? "").isEmpty
        guard needsName || needsAvatar else { return }
        guard profileFetchingUID != uid else { return }
        profileFetchingUID = uid
        defer { if profileFetchingUID == uid { profileFetchingUID = nil } }
        let roomIDs = rooms.map(\.id)
        guard let prof = try? await Signal.profile(cookie: acc, rooms: roomIDs),
              self.currentUserID == uid else { return }
        let cleanName = prof.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAvatar = prof.avatar?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty || !(cleanAvatar ?? "").isEmpty {
            self.saveProfile(AccountProfile(user_id: uid, nickname: cleanName, avatar: cleanAvatar))
        }
    }

    private func backfillProfileIfNeeded() {
        Task { await self.refreshProfileIfNeeded() }
    }

    func cacheBadge(roomID: String, channelID: String) -> CacheBadgeInfo? {
        if let local = localTickets.first(where: { $0.room_id == roomID && $0.channel_id == channelID }),
           local.remainingSeconds > 60 {
            return CacheBadgeInfo(remainingSeconds: local.remainingSeconds, sourceLabel: "本机")
        }
        if let remote = remoteStatus?.credentials?.first(where: {
            $0.room_id == roomID && $0.channel_id == channelID && $0.valid && $0.remaining_seconds > 60
        }) {
            return CacheBadgeInfo(remainingSeconds: remote.remaining_seconds, sourceLabel: "远端")
        }
        return nil
    }

    func hasCachedCredential(roomID: String, channelID: String) -> Bool {
        cacheBadge(roomID: roomID, channelID: channelID) != nil
    }

    func isRemoteScheduled(roomID: String, channelID: String) -> Bool {
        remoteStatus?.channels?.contains { $0.room_id == roomID && $0.channel_id == channelID } == true
    }

    func refreshLocalTickets() {
        localTickets = TicketStore.allTickets(user: currentUserID)
    }

    private var remoteRevision = UUID()

    private func resetRemoteStatus() {
        remoteRevision = UUID()
        remoteBusy = false
        remoteStatus = nil
        remoteError = nil
        notice = nil
    }

    private func updateRemote(_ operation: ((String, String, String) async throws -> String)? = nil) async {
        guard !remoteBusy, hasRemoteConfigured, !currentUserID.isEmpty else { return }
        let revision = remoteRevision
        let user = currentUserID
        let address = remoteURL
        let key = apiKey
        remoteBusy = true
        defer { if remoteRevision == revision { remoteBusy = false } }
        if let operation {
            do {
                let message = try await operation(address, key, user)
                guard remoteRevision == revision else { return }
                notice = message
            } catch {
                if remoteRevision == revision { self.error = error.localizedDescription }
                return
            }
        }
        do {
            let status = try await TicketResolver.fetchRemoteStatus(address: address, key: key, user: user)
            guard remoteRevision == revision else { return }
            remoteStatus = status
            remoteError = nil
        } catch {
            guard remoteRevision == revision else { return }
            remoteStatus = nil
            remoteError = error.localizedDescription
        }
    }

    func refreshRemoteStatus() async {
        refreshLocalTickets()
        await updateRemote()
    }

    func syncCookieToRemote() async {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        await updateRemote { address, key, user in
            try await TicketResolver.syncCookie(address: address, key: key, user: user, cookie: trimmed)
            return "已同步账号 " + user
        }
    }

    func triggerRemoteRefresh() async {
        await updateRemote { address, key, user in
            try await TicketResolver.triggerRemoteRefresh(address: address, key: key, user: user)
            try? await Task.sleep(for: .milliseconds(700))
            return "已提交当前账号的刷新请求"
        }
    }

    func toggleRemoteSchedule(room: VoiceRoom, channel: VoiceChannel) async {
        let include = !isRemoteScheduled(roomID: room.id, channelID: channel.id)
        let target = RemoteChannelTarget(room_id: room.id, channel_id: channel.id, label: "\(room.name) / \(channel.name)")
        await updateRemote { address, key, user in
            try await TicketResolver.setRemoteChannel(address: address, key: key, user: user, target: target, include: include)
            return include ? "已加入当前账号的定时刷新" : "已从当前账号的定时刷新移除"
        }
    }

    func removeLocalTicket(_ ticket: Ticket) {
        TicketStore.removeTicket(user: ticket.user_id, room: ticket.room_id, channel: ticket.channel_id)
        refreshLocalTickets()
    }

    func clearLocalTickets() {
        TicketStore.clearTickets(user: currentUserID)
        refreshLocalTickets()
        notice = "已清空本机凭据缓存"
    }

    func prefetchCredential(for target: VoiceChannel) async {
        guard let room, !loading, phase == .idle, prefetchingChannelID == nil, resolvingChannelID == nil else { return }
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { error = "请先输入账号 Cookie"; return }
        prefetchingChannelID = target.id
        defer { prefetchingChannelID = nil }
        do {
            let cred = try await Signal.acquire(room: room.id, channel: target.id, cookie: trimmed, requireEmpty: true)
            TicketResolver.storeLive(cred, room: room.id)
            refreshLocalTickets()
            notice = "「\(target.name)」凭据已缓存（11.5h 零痕迹）"
        } catch {
            self.error = error.localizedDescription
        }
    }

    func prefetchEmptyChannels() async {
        guard let room, !loading, phase == .idle, prefetchingChannelID == nil, resolvingChannelID == nil else { return }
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
            notice = "已预取 \(succeeded) 个无人频道凭据"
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
                if let current = channel, selection == joinedRoomID {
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
        media.warning = { [weak self] in self?.notice = $0 }
        media.joined = { [weak self] in
            guard let self, self.phase == .connecting else { return }
            self.timeout?.cancel()
            self.timeout = nil
            self.phase = .listening
            self.didAutoReconnect = false
            if !self.signalingInChannel, let tempSession = self.credentials?.session_id, !tempSession.isEmpty {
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
                self.error = "缓存凭据已失效（RTC \(code)），已自动清除缓存。请刷新远端或重新获取凭据。"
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
            loadSavedProfile()
            absorbMemberProfile(from: rooms.flatMap { $0.members ?? [] })
            backfillProfileIfNeeded()
            if hasRemoteConfigured {
                Task { await self.refreshRemoteStatus() }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func open(_ choice: VoiceRoom) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        rosterStale = false
        room = choice
        channels = []
        refreshLocalTickets()
        do {
            channels = try await Signal.channels(in: choice.id, cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
            if hasRemoteConfigured && remoteStatus == nil {
                Task { await self.refreshRemoteStatus() }
            }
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
        guard let room, !loading, phase == .idle, resolvingChannelID == nil else { return }
        let stealth = joinInvisible
        let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = currentUserID

        // Step 1: In stealth mode, resolve local/remote cache BEFORE switching to connecting view
        // so we NEVER flash screens or accidentally send enter_channel/exit_channel.
        var cachedCredential: Credentials?
        if stealth {
            resolvingChannelID = target.id
            let lookup = await TicketResolver.resolveCached(
                user: user, room: room.id, channel: target.id,
                address: remoteURL, key: apiKey
            )
            resolvingChannelID = nil
            switch lookup {
            case .hit(let cred):
                cachedCredential = cred
                refreshLocalTickets()
            case .remoteFailed(let reason):
                error = "远端凭据拉取失败（\(reason)）。已拦截黑盒信令以保护隐身，请检查远端服务连接。"
                return
            case .miss:
                if !allowLiveAcquire && (strictStealth || target.count > 0) {
                    pendingStealthJoin = PendingStealthJoin(room: room, channel: target, publisher: publisher)
                    return
                }
            }
        }

        phase = .connecting
        showVoiceStage = true
        requestedPublisher = publisher
        channel = target
        joinedRoomID = room.id
        invisible = stealth
        signalingInChannel = !stealth
        usedCache = cachedCredential != nil
        waitingForSignal = cachedCredential == nil
        let connID = UUID()
        connectionID = connID

        do {
            let resolved: Credentials
            if let cached = cachedCredential {
                signalingInChannel = false
                resolved = cached
            } else if stealth {
                var live = try await Signal.join(room: room.id, channel: target.id, cookie: trimmedCookie, rtcOnly: true)
                let exp = TicketResolver.storeLive(live, room: room.id)
                live.source = "短暂取票 · 已退信令"
                live.expireAt = exp
                signalingInChannel = false
                resolved = live
                refreshLocalTickets()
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
                    let normalized = Ticket.make(user: fresh.user_id, room: fresh.room_id, channel: fresh.channel_id,
                                                 app: fresh.app_id, token: fresh.token, expireAt: freshExp)
                    TicketStore.saveTicket(normalized)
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
        let wasSignaling = signalingInChannel
        let sound = media.sharedSound
        phase = .leaving
        reconnecting = true
        retryTask = Task {
            await finishLeaving(keepStage: true)
            guard !Task.isCancelled else { return }
            phase = .connecting
            channel = target
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled, phase == .connecting else { return }
            phase = .idle
            reconnecting = false
            retryTask = nil
            media.sharedSound = sound
            // In stealth mode, NEVER allow live enter/exit during auto-reconnect.
            await join(target, watching: publisher, allowLiveAcquire: wasSignaling)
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
        guard phase != .idle, phase != .leaving else {
            showVoiceStage = false
            return
        }
        phase = .leaving
        if waitingForSignal { return }
        await finishLeaving()
    }

    private func finishLeaving(keepStage: Bool = false) async {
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
        if !keepStage { showVoiceStage = false }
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

    func setPTTPressed(_ pressed: Bool) {
        guard phase == .listening, mic else { return }
        media.setPTTPressed(pressed)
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
