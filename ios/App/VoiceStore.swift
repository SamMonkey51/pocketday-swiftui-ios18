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

    enum PlatformFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case xhh = "黑盒"
        case oopz = "Oopz"
        var id: String { rawValue }
    }

    struct PendingPasswordJoin: Identifiable {
        let id = UUID()
        let room: VoiceRoom
        let channel: VoiceChannel
        let publisher: String?
    }

    private static let rtcAuthErrors: Set<Int> = [-1000, -1009, -1010, -1025, -1026, -1109, -1110, -3320, -100018]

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
    @Published var showOopzLoginSheet = false
    @Published private(set) var oopzAuth: OopzAuthRecord?
    @Published private(set) var didLoadOopzAreas = false
    @Published private(set) var oopzRooms = [VoiceRoom]()
    @Published private(set) var oopzManualRooms = [VoiceRoom]()
    @Published private(set) var oopzGroups = [OopzChannelGroup]()
    @Published private(set) var oopzTextChannels = [VoiceChannel]()
    @Published private(set) var oopzAreaMembers = [OopzAreaMember]()
    @Published private(set) var oopzAreaMembersLoading = false
    @Published private(set) var oopzChatMessages = [OopzChatMessage]()
    @Published private(set) var oopzChatLoading = false
    @Published private(set) var oopzChatSending = false
    @Published var activeOopzTextChannel: VoiceChannel?
    @Published private(set) var oopzLoading = false
    @Published private(set) var oopzStealthBusy = false
    @Published private(set) var oopzWatchBusy = false
    @Published var platformFilter: PlatformFilter = {
        let raw = UserDefaults.standard.string(forKey: "platformFilter") ?? PlatformFilter.all.rawValue
        return PlatformFilter(rawValue: raw) ?? .all
    }() {
        didSet { UserDefaults.standard.set(platformFilter.rawValue, forKey: "platformFilter") }
    }
    @Published var pendingPasswordJoin: PendingPasswordJoin?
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
        let plat = joinedPlatform == .oopz ? "Oopz · \(media.activeProvider.badgeText)" : "黑盒 · Volc"
        if !signalingInChannel && invisible { return "\(plat) · 完全隐身" }
        if !signalingInChannel { return "\(plat) · 仅语音连接" }
        if invisible { return "\(plat) · 频道可见" }
        return "\(plat) · 普通模式"
    }
    var shortStealthBadge: String {
        let prefix = joinedPlatform == .oopz ? "Oopz · " : ""
        if !signalingInChannel && invisible { return prefix + "完全隐身" }
        if !signalingInChannel { return prefix + "仅语音" }
        return prefix + "普通在线"
    }
    var hasAnyAccount: Bool { !currentUserID.isEmpty || oopzAuth != nil }
    var didLoadAnyPlatform: Bool { didLoadRooms || didLoadOopzAreas }
    var allCombinedRooms: [VoiceRoom] {
        var out = [VoiceRoom]()
        if platformFilter == .all || platformFilter == .xhh {
            out.append(contentsOf: rooms)
        }
        if platformFilter == .all || platformFilter == .oopz {
            let subscribedIDs = Set(oopzRooms.map(\.id))
            out.append(contentsOf: oopzRooms)
            out.append(contentsOf: oopzManualRooms.filter { !subscribedIDs.contains($0.id) })
        }
        return out
    }
    var oopzDeviceID: String {
        if let existing = oopzAuth?.device_id, !existing.isEmpty { return existing }
        if let saved = UserDefaults.standard.string(forKey: "oopzDeviceID"), !saved.isEmpty { return saved }
        let created = UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: "oopzDeviceID")
        return created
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
        if let id = joinedRoomID, let match = allCombinedRooms.first(where: { $0.id == id }) {
            return match.name
        }
        return room?.name ?? "语音频道"
    }

    func roomName(for roomID: String, platform: VoicePlatform = .xhh) -> String {
        if platform == .oopz {
            if let match = (oopzRooms + oopzManualRooms).first(where: { $0.room_id == roomID || $0.id == roomID }) {
                return match.name
            }
            return "Oopz 域 \(roomID)"
        }
        return rooms.first(where: { $0.room_id == roomID || $0.id == roomID })?.name ?? "房间 \(roomID)"
    }

    func findRoom(by id: String) -> VoiceRoom? {
        allCombinedRooms.first(where: { $0.id == id }) ??
            rooms.first(where: { $0.id == id }) ??
            oopzRooms.first(where: { $0.id == id }) ??
            oopzManualRooms.first(where: { $0.id == id })
    }

    let media = Media()
    let playback = PlaybackControls()
    let picture = SharePicture()

    private var credentials: Credentials?
    private var connectionID: UUID?
    private var joinedRoomID: String?
    private var joinedRawRoomID: String?
    private(set) var joinedPlatform: VoicePlatform = .xhh
    private var usedCache = false
    private var didAutoReconnect = false
    private var didAutoRefreshOopzCache = false
    private var signalMonitor: Task<Void, Never>?
    private var credentialWatcher: Task<Void, Never>?
    private var oopzConnectedPoller: Task<Void, Never>?
    private var waitingForSignal = false
    private var timeout: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var refreshing = false
    private var lastRefresh = Date.distantPast
    private var profileFetchingUID: String?

    private var favoritesKey: String? {
        let uid = currentUserID
        if !uid.isEmpty { return "favorites.user_heybox_id=" + uid }
        if let oopzUID = oopzAuth?.uid, !oopzUID.isEmpty { return "favorites.oopz_uid=" + oopzUID }
        return nil
    }

    private func loadFavorites() {
        if let key = favoritesKey, let data = UserDefaults.standard.data(forKey: key) {
            favorites = (try? JSONDecoder().decode([Favorite].self, from: data)) ?? []
        } else {
            favorites = []
        }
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

    func cacheBadge(roomID: String, channelID: String, platform: VoicePlatform = .xhh) -> CacheBadgeInfo? {
        let rawRoomID = roomID.hasPrefix("oopz:") ? String(roomID.dropFirst("oopz:".count)) : roomID
        if platform == .oopz || roomID.hasPrefix("oopz:") {
            if let local = localTickets.first(where: { $0.isOopz && $0.room_id == rawRoomID && $0.channel_id == channelID }),
               local.remainingSeconds > 60 {
                return CacheBadgeInfo(remainingSeconds: local.remainingSeconds, sourceLabel: "本机")
            }
            return nil
        }
        if let local = localTickets.first(where: { !$0.isOopz && $0.room_id == rawRoomID && $0.channel_id == channelID }),
           local.remainingSeconds > 60 {
            return CacheBadgeInfo(remainingSeconds: local.remainingSeconds, sourceLabel: "本机")
        }
        if let remote = remoteStatus?.credentials?.first(where: {
            $0.room_id == rawRoomID && $0.channel_id == channelID && $0.valid && $0.remaining_seconds > 60
        }) {
            return CacheBadgeInfo(remainingSeconds: remote.remaining_seconds, sourceLabel: "远端")
        }
        return nil
    }

    func hasCachedCredential(roomID: String, channelID: String, platform: VoicePlatform = .xhh) -> Bool {
        cacheBadge(roomID: roomID, channelID: channelID, platform: platform) != nil
    }

    func isRemoteScheduled(roomID: String, channelID: String) -> Bool {
        remoteStatus?.channels?.contains { $0.room_id == roomID && $0.channel_id == channelID } == true
    }

    func refreshLocalTickets() {
        var combined = TicketStore.allTickets(user: currentUserID)
        if let uid = oopzAuth?.uid, !uid.isEmpty {
            combined.append(contentsOf: TicketStore.allOopzTickets(user: uid))
        }
        localTickets = combined
    }

    // MARK: - OOPZ Account & Areas

    func restoreOopzLogin() async {
        guard oopzAuth == nil, let saved = TicketStore.readOopzAuth() else { return }
        oopzAuth = saved
        if favorites.isEmpty { loadFavorites() }
        refreshLocalTickets()
        await discoverOopzAreas()
        await refreshOopzProfileIfNeeded()
    }

    func applyOopzLogin(_ record: OopzAuthRecord) async {
        var merged = record
        if merged.device_id.isEmpty { merged.device_id = oopzDeviceID }
        if let prev = oopzAuth, prev.uid == merged.uid {
            if merged.nickname.isEmpty { merged.nickname = prev.nickname }
            if (merged.avatar ?? "").isEmpty { merged.avatar = prev.avatar }
            if (merged.common_id ?? "").isEmpty { merged.common_id = prev.common_id }
        }
        oopzAuth = merged
        _ = TicketStore.saveOopzAuth(merged)
        if favorites.isEmpty { loadFavorites() }
        refreshLocalTickets()
        await discoverOopzAreas()
        await refreshOopzProfileIfNeeded()
        notice = merged.nickname.isEmpty ? "Oopz 登录成功" : "Oopz 登录成功：\(merged.nickname)"
    }

    func refreshOopzProfileIfNeeded() async {
        guard let auth = oopzAuth else { return }
        let needsName = auth.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let needsAvatar = (auth.avatar ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let needsCommon = (auth.common_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard needsName || needsAvatar || needsCommon else { return }
        guard let profs = try? await Signal.oopzPersonInfos(auth: auth, uids: [auth.uid]),
              let prof = profs[auth.uid],
              var current = oopzAuth, current.uid == auth.uid else { return }
        if needsName, let n = prof.nickname, !n.isEmpty { current.nickname = n }
        if needsAvatar, let a = prof.avatar, !a.isEmpty { current.avatar = a }
        if needsCommon, let c = prof.common_id, !c.isEmpty { current.common_id = c }
        oopzAuth = current
        _ = TicketStore.saveOopzAuth(current)
    }

    func logoutOopz() {
        guard phase == .idle || joinedPlatform != .oopz else {
            error = "退出 Oopz 账号前请先离开当前 Oopz 语音频道"
            return
        }
        if let existing = activeCaptcha {
            activeCaptcha = nil
            existing.finish(nil)
        }
        showOopzLoginSheet = false
        _ = TicketStore.clearOopzAuth()
        oopzAuth = nil
        oopzRooms = []
        oopzManualRooms = []
        didLoadOopzAreas = false
        if room?.platform == .oopz {
            room = nil
            channels = []
        }
        refreshLocalTickets()
        notice = "已退出 Oopz 账号"
    }

    func toggleOopzStealth() async {
        guard let auth = oopzAuth, !oopzStealthBusy else { return }
        let next = !auth.stealth
        oopzStealthBusy = true
        defer { oopzStealthBusy = false }
        do {
            try await Signal.oopzSetStealth(auth: auth, stealth: next)
            if var cur = oopzAuth, cur.uid == auth.uid {
                cur.stealth = next
                oopzAuth = cur
                _ = TicketStore.saveOopzAuth(cur)
            }
            notice = next ? "Oopz 已切换为隐身模式" : "Oopz 已切换为在线状态"
        } catch {
            self.error = "切换 Oopz 隐身状态失败：\(error.localizedDescription)"
        }
    }

    private func mergeOopzRooms(_ fresh: [VoiceRoom], previous: [VoiceRoom]) -> [VoiceRoom] {
        let prevByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        return fresh.map { room in
            let old = prevByID[room.id]
            let avatar = (room.avatar ?? "").isEmpty ? old?.avatar : room.avatar
            return VoiceRoom(
                room_id: room.room_id, avatar: avatar, name: room.name,
                count: room.count ?? old?.count, members: room.members ?? old?.members,
                platform: room.platform, areaCode: room.areaCode ?? old?.areaCode
            )
        }
    }

    private func updateOopzRoomSummary(areaID: String, voiceChannels: [VoiceChannel]) {
        let allMembers = voiceChannels.flatMap { $0.members ?? [] }
        var seen = Set<String>()
        let uniqueMembers = allMembers.filter { seen.insert($0.user_id).inserted }
        let total = uniqueMembers.count
        let targetID = "oopz:" + areaID
        if let idx = oopzRooms.firstIndex(where: { $0.id == targetID }) {
            let r = oopzRooms[idx]
            oopzRooms[idx] = VoiceRoom(room_id: r.room_id, avatar: r.avatar, name: r.name,
                                       count: total, members: uniqueMembers, platform: .oopz, areaCode: r.areaCode)
        }
        if let idx = oopzManualRooms.firstIndex(where: { $0.id == targetID }) {
            let r = oopzManualRooms[idx]
            oopzManualRooms[idx] = VoiceRoom(room_id: r.room_id, avatar: r.avatar, name: r.name,
                                             count: total, members: uniqueMembers, platform: .oopz, areaCode: r.areaCode)
        }
    }

    func loadOopzAreaMembers(areaID: String) async {
        guard let auth = oopzAuth, !oopzAreaMembersLoading else { return }
        oopzAreaMembersLoading = true
        defer { oopzAreaMembersLoading = false }
        do {
            let res = try await Signal.oopzAreaMembers(auth: auth, areaID: areaID, offsetStart: 0, offsetEnd: 99)
            guard oopzAuth?.uid == auth.uid, room?.room_id == areaID else { return }
            let sorted = (res.members ?? []).sorted { lhs, rhs in
                if lhs.online != rhs.online { return lhs.online && !rhs.online }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            oopzAreaMembers = sorted
            for m in sorted {
                if let cid = m.common_id, !cid.isEmpty {
                    media.registerAlias(commonID: cid, userID: m.user_id)
                }
            }
        } catch {
            // Keep prior member list silently if background fetch fails
        }
    }

    func loadOopzChatMessages(areaID: String, channelID: String, beforeID: String = "") async {
        guard let auth = oopzAuth, !oopzChatLoading else { return }
        oopzChatLoading = true
        defer { oopzChatLoading = false }
        do {
            let res = try await Signal.oopzChatMessages(auth: auth, areaID: areaID, channelID: channelID, beforeID: beforeID, size: 40)
            guard oopzAuth?.uid == auth.uid, activeOopzTextChannel?.id == channelID else { return }
            let incoming = res.messages ?? []
            if beforeID.isEmpty {
                oopzChatMessages = incoming
            } else {
                let existingIDs = Set(oopzChatMessages.map(\.msg_id))
                let prepended = incoming.filter { !existingIDs.contains($0.msg_id) }
                oopzChatMessages = prepended + oopzChatMessages
            }
        } catch {
            self.error = "读取 Oopz 聊天消息失败：\(error.localizedDescription)"
        }
    }

    func sendOopzChatMessage(areaID: String, channelID: String, content: String, replyID: String = "") async -> Bool {
        guard let auth = oopzAuth, !oopzChatSending else { return false }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        oopzChatSending = true
        defer { oopzChatSending = false }
        do {
            _ = try await Signal.oopzChatSend(auth: auth, areaID: areaID, channelID: channelID, content: trimmed, replyID: replyID)
            await loadOopzChatMessages(areaID: areaID, channelID: channelID)
            return true
        } catch {
            self.error = "发送 Oopz 消息失败：\(error.localizedDescription)"
            return false
        }
    }

    func recallOopzChatMessage(_ msg: OopzChatMessage) async {
        guard let auth = oopzAuth else { return }
        do {
            try await Signal.oopzChatRecall(auth: auth, areaID: msg.area_id, channelID: msg.channel_id,
                                            messageID: msg.msg_id, timestampMS: msg.send_time_ms)
            await loadOopzChatMessages(areaID: msg.area_id, channelID: msg.channel_id)
        } catch {
            self.error = "撤回消息失败：\(error.localizedDescription)"
        }
    }

    func discoverOopzAreas() async {
        guard let auth = oopzAuth, !oopzLoading else { return }
        oopzLoading = true
        defer { oopzLoading = false }
        do {
            let list = try await Signal.oopzAreas(auth: auth)
            guard oopzAuth?.uid == auth.uid else { return }
            oopzRooms = mergeOopzRooms(list.map { $0.toVoiceRoom() }, previous: oopzRooms)
            didLoadOopzAreas = true
            refreshLocalTickets()
        } catch {
            self.error = "加载 Oopz 域列表失败：\(error.localizedDescription)"
        }
    }

    func findAndAddOopzArea(code: String, isInvite: Bool) async -> VoiceRoom? {
        guard let auth = oopzAuth else {
            error = "请先登录 Oopz 账号"
            return nil
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            error = "请输入 Oopz 域号或邀请码"
            return nil
        }
        do {
            let found = try await Signal.oopzFindArea(auth: auth, code: trimmed, isInvite: isInvite)
            let roomObj = found.toVoiceRoom()
            if !oopzRooms.contains(where: { $0.id == roomObj.id }) &&
                !oopzManualRooms.contains(where: { $0.id == roomObj.id }) {
                oopzManualRooms.append(roomObj)
            }
            didLoadOopzAreas = true
            notice = "已找到 Oopz 域「\(roomObj.name)」"
            return roomObj
        } catch {
            self.error = "查找 Oopz 域失败：\(error.localizedDescription)"
            return nil
        }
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
        if ticket.isOopz {
            TicketStore.removeOopzTicket(user: ticket.user_id, area: ticket.room_id, channel: ticket.channel_id)
        } else {
            TicketStore.removeTicket(user: ticket.user_id, room: ticket.room_id, channel: ticket.channel_id)
        }
        refreshLocalTickets()
    }

    func clearLocalTickets() {
        TicketStore.clearTickets(user: currentUserID)
        if let uid = oopzAuth?.uid, !uid.isEmpty {
            TicketStore.clearOopzTickets(user: uid)
        }
        refreshLocalTickets()
        notice = "已清空本机凭据缓存"
    }

    func prefetchCredential(for target: VoiceChannel) async {
        guard let room, !loading, phase == .idle, prefetchingChannelID == nil, resolvingChannelID == nil else { return }
        prefetchingChannelID = target.id
        defer { prefetchingChannelID = nil }
        if room.platform == .oopz {
            guard let auth = oopzAuth else { error = "请先登录 Oopz 账号"; return }
            guard target.count == 0 else { error = "频道当前有人，已取消预取凭据"; return }
            do {
                let res = try await Signal.oopzEnter(auth: auth, areaID: room.room_id, channelID: target.id, password: "", rtcOnly: true)
                let expDate = Date(timeIntervalSince1970: TimeInterval(res.expire_at))
                let ticket = Ticket.makeOopz(user: auth.uid, area: room.room_id, channel: target.id,
                                             provider: res.provider, app: res.app_id, token: res.token,
                                             rtcRoomID: res.room_id, rtcUserID: res.user_id, pid: res.pid, expireAt: expDate)
                TicketStore.saveOopzTicket(ticket)
                refreshLocalTickets()
                notice = "Oopz「\(target.name)」凭据已缓存（46h 零痕迹）"
            } catch {
                self.error = error.localizedDescription
            }
            return
        }
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { error = "请先输入账号 Cookie"; return }
        do {
            let cred = try await Signal.acquire(room: room.room_id, channel: target.id, cookie: trimmed, requireEmpty: true)
            TicketResolver.storeLive(cred, room: room.room_id)
            refreshLocalTickets()
            notice = "「\(target.name)」凭据已缓存（11.5h 零痕迹）"
        } catch {
            self.error = error.localizedDescription
        }
    }

    func prefetchEmptyChannels() async {
        guard let room, !loading, phase == .idle, prefetchingChannelID == nil, resolvingChannelID == nil else { return }
        let targets = channels.filter { $0.count == 0 && !$0.hasPassword && !hasCachedCredential(roomID: room.room_id, channelID: $0.id, platform: room.platform) }
        guard !targets.isEmpty else {
            notice = "当前没有需要预取的无人频道"
            return
        }
        var succeeded = 0
        if room.platform == .oopz {
            guard let auth = oopzAuth else { error = "请先登录 Oopz 账号"; return }
            for target in targets {
                prefetchingChannelID = target.id
                do {
                    let res = try await Signal.oopzEnter(auth: auth, areaID: room.room_id, channelID: target.id, password: "", rtcOnly: true)
                    let expDate = Date(timeIntervalSince1970: TimeInterval(res.expire_at))
                    let ticket = Ticket.makeOopz(user: auth.uid, area: room.room_id, channel: target.id,
                                                 provider: res.provider, app: res.app_id, token: res.token,
                                                 rtcRoomID: res.room_id, rtcUserID: res.user_id, pid: res.pid, expireAt: expDate)
                    TicketStore.saveOopzTicket(ticket)
                    succeeded += 1
                    refreshLocalTickets()
                } catch {
                    self.error = "「\(target.name)」" + error.localizedDescription
                    break
                }
            }
        } else {
            let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
            for target in targets {
                prefetchingChannelID = target.id
                do {
                    let cred = try await Signal.acquire(room: room.room_id, channel: target.id, cookie: trimmed, requireEmpty: true)
                    TicketResolver.storeLive(cred, room: room.room_id)
                    succeeded += 1
                    refreshLocalTickets()
                } catch {
                    self.error = "「\(target.name)」" + error.localizedDescription
                    break
                }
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
        guard let choice = findRoom(by: item.roomID), phase == .idle, !loading else { return }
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
        await restoreOopzLogin()
        guard cookie.isEmpty, let data = TicketStore.read("cookie"), let saved = String(data: data, encoding: .utf8) else { return }
        cookie = saved
        remember = true
        await discover()
    }

    func refreshRoster(includeRooms: Bool, notification: Bool = false) async {
        if notification && Date().timeIntervalSince(lastRefresh) < 4 { return }
        guard !refreshing, !loading, didLoadAnyPlatform, phase == .idle || phase == .listening else { return }
        lastRefresh = Date()
        refreshing = true
        defer { refreshing = false }
        let account = cookie
        let activeOopzUID = oopzAuth?.uid
        let selectedRoom = room
        let connID = connectionID
        let shouldIncludeRooms = includeRooms && !(showVoiceStage && media.selected != nil)
        do {
            if let selectedRoom {
                if selectedRoom.platform == .oopz {
                    if let auth = oopzAuth {
                        let snap = try await Signal.oopzAreaSnapshot(auth: auth, areaID: selectedRoom.room_id, priority: .utility)
                        let updated = (snap.voice_channels ?? []).map { $0.toVoiceChannel() }
                        let updatedGroups = snap.groups ?? []
                        let updatedText = (snap.text_channels ?? []).map { $0.toVoiceChannel() }
                        guard oopzAuth?.uid == activeOopzUID, room?.id == selectedRoom.id, !loading, connectionID == connID else { return }
                        if channels != updated { channels = updated }
                        if oopzGroups != updatedGroups { oopzGroups = updatedGroups }
                        if oopzTextChannels != updatedText { oopzTextChannels = updatedText }
                        updateOopzRoomSummary(areaID: selectedRoom.room_id, voiceChannels: updated)
                        registerOopzMemberAliases(from: updated)
                        if let current = channel, selectedRoom.id == joinedRoomID {
                            if let match = updated.first(where: { $0.id == current.id }) {
                                if channel != match { channel = match }
                            } else {
                                if !rosterStale { rosterStale = true }
                                return
                            }
                        }
                        if rosterStale { rosterStale = false }
                    }
                } else if didLoadRooms {
                    let updated = try await Signal.channels(in: selectedRoom.room_id, cookie: account.trimmingCharacters(in: .whitespacesAndNewlines), priority: .utility)
                    guard cookie == account, room?.id == selectedRoom.id, !loading, connectionID == connID else { return }
                    if channels != updated { channels = updated }
                    if let current = channel, selectedRoom.id == joinedRoomID {
                        if let match = updated.first(where: { $0.id == current.id }) {
                            if channel != match { channel = match }
                        } else {
                            if !rosterStale { rosterStale = true }
                            return
                        }
                    }
                    if rosterStale { rosterStale = false }
                }
            }
            if shouldIncludeRooms {
                if didLoadRooms && !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let updated = try await Signal.rooms(cookie: account.trimmingCharacters(in: .whitespacesAndNewlines), priority: .utility)
                    if cookie == account && !loading && rooms != updated { rooms = updated }
                }
                if let auth = oopzAuth, didLoadOopzAreas {
                    if let updatedAreas = try? await Signal.oopzAreas(auth: auth, priority: .utility), oopzAuth?.uid == auth.uid {
                        let mapped = mergeOopzRooms(updatedAreas.map { $0.toVoiceRoom() }, previous: oopzRooms)
                        if oopzRooms != mapped { oopzRooms = mapped }
                    }
                }
            }
        } catch {
            if room?.id == selectedRoom?.id && !rosterStale { rosterStale = true }
        }
    }

    private func registerOopzMemberAliases(from list: [VoiceChannel]) {
        for ch in list {
            for m in ch.members ?? [] {
                if let cid = m.commonID, !cid.isEmpty {
                    media.registerAlias(commonID: cid, userID: m.user_id)
                }
            }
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
            if self.joinedPlatform == .oopz {
                self.didAutoRefreshOopzCache = false
                self.startOopzConnectedPoller()
            }
            self.watchRequestedScreen()
            self.startPlaybackControls()
            Task { await self.refreshRoster(includeRooms: false) }
        }
        media.failed = { [weak self] code, message in
            guard let self, let connID = self.connectionID else { return }
            if self.usedCache && Self.rtcAuthErrors.contains(code) {
                let isOopz = self.joinedPlatform == .oopz
                let user = isOopz ? (self.oopzAuth?.uid ?? "") : self.currentUserID
                let rawRoomID = self.joinedRawRoomID ?? ""
                let channelID = self.channel?.id ?? ""
                let addr = self.remoteURL
                let key = self.apiKey
                if isOopz {
                    TicketStore.removeOopzTicket(user: user, area: rawRoomID, channel: channelID)
                } else {
                    TicketStore.removeTicket(user: user, room: rawRoomID, channel: channelID)
                }
                self.refreshLocalTickets()
                // Mirror PC VoiceDesk (MainWindow.Oopz.cs:1110-1126): auto-refresh Oopz expired cache once
                // if the channel does not require a password.
                if isOopz, !self.didAutoRefreshOopzCache, let target = self.channel, !target.hasPassword,
                   let joinedRoom = self.findRoom(by: "oopz:" + rawRoomID) {
                    self.didAutoRefreshOopzCache = true
                    let pub = self.media.selected.flatMap { self.media.screens[$0] } ?? self.requestedPublisher
                    let wasStealth = self.invisible
                    self.notice = "Oopz 缓存凭据已失效，正在自动获取新凭据..."
                    Task {
                        guard self.connectionID == connID else { return }
                        await self.finishLeaving(keepStage: true)
                        await self.joinOopz(room: joinedRoom, target: target, watching: pub, password: "", stealth: wasStealth, forceRefresh: true)
                    }
                    return
                }
                self.error = "缓存凭据已失效（RTC \(code)），已自动清除缓存。请重新加入获取最新凭据。"
                Task {
                    guard self.connectionID == connID else { return }
                    await self.leave()
                    if !isOopz {
                        await TicketResolver.deleteRemoteCredential(address: addr, key: key, user: user, room: rawRoomID, channel: channelID)
                        if self.hasRemoteConfigured { await self.refreshRemoteStatus() }
                    }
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
        oopzGroups = []
        oopzTextChannels = []
        oopzAreaMembers = []
        oopzChatMessages = []
        activeOopzTextChannel = nil
        refreshLocalTickets()
        do {
            if choice.platform == .oopz {
                guard let auth = oopzAuth else { throw VoiceError("请先登录 Oopz 账号") }
                let snap = try await Signal.oopzAreaSnapshot(auth: auth, areaID: choice.room_id)
                let voice = (snap.voice_channels ?? []).map { $0.toVoiceChannel() }
                channels = voice
                oopzGroups = snap.groups ?? []
                oopzTextChannels = (snap.text_channels ?? []).map { $0.toVoiceChannel() }
                updateOopzRoomSummary(areaID: choice.room_id, voiceChannels: voice)
                registerOopzMemberAliases(from: voice)
                Task { await self.loadOopzAreaMembers(areaID: choice.room_id) }
            } else {
                channels = try await Signal.channels(in: choice.room_id, cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
                if hasRemoteConfigured && remoteStatus == nil {
                    Task { await self.refreshRemoteStatus() }
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func watchRequestedScreen() {
        guard phase == .listening, let publisher = requestedPublisher else { return }
        if joinedPlatform == .oopz {
            if let member = channel?.members?.first(where: { $0.user_id == publisher || $0.commonID == publisher }) {
                requestedPublisher = nil
                Task { await self.watchOopzMember(member) }
                return
            }
            if let stream = media.screens.first(where: { $0.value == publisher || $0.key == publisher })?.key {
                requestedPublisher = nil
                media.select(stream)
            }
            return
        }
        guard let stream = media.screens.first(where: { $0.value == publisher })?.key else { return }
        requestedPublisher = nil
        media.select(stream)
    }

    func selectScreen(_ stream: String?) {
        requestedPublisher = nil
        media.select(stream)
    }

    func watchChannelMember(_ member: VoiceChannel.Member) async {
        guard phase == .listening else { return }
        if joinedPlatform == .oopz {
            await watchOopzMember(member)
            return
        }
        if let stream = media.screens.first(where: { $0.value == member.user_id })?.key {
            requestedPublisher = nil
            media.select(stream)
        } else {
            requestedPublisher = member.user_id
            watchRequestedScreen()
        }
    }

    func reconnectCurrentScreen() {
        guard let current = media.selected else { return }
        if joinedPlatform == .oopz && media.activeProvider == .agora {
            let rawPub = media.screens[current] ?? (current.hasPrefix("oopz-watch:") ? String(current.dropFirst("oopz-watch:".count)) : current)
            if let member = channel?.members?.first(where: { $0.user_id == rawPub || $0.commonID == rawPub }) {
                media.select(nil)
                Task { await self.watchOopzMember(member) }
                return
            }
        }
        media.select(current, retry: true)
    }

    func watchOopzMember(_ member: VoiceChannel.Member) async {
        guard phase == .listening, joinedPlatform == .oopz, let auth = oopzAuth, let ch = channel else { return }
        let streamKey = "oopz-watch:\(member.user_id)"
        if media.selected == streamKey || media.selected == member.user_id {
            media.select(nil)
            return
        }
        if media.activeProvider == .trtc {
            media.select(member.user_id)
            return
        }
        guard !oopzWatchBusy else { return }
        oopzWatchBusy = true
        defer { oopzWatchBusy = false }
        let connID = connectionID
        let anchorUID: UInt = {
            if let cid = member.commonID, let parsed = UInt(cid), parsed > 0 { return parsed }
            return media.resolveAgoraUID(for: member.user_id)
        }()
        do {
            let signRes = try await Signal.oopzScreenSign(auth: auth, optType: "RECEIVE", channelID: ch.id, anchor: member.user_id)
            guard phase == .listening, connectionID == connID else { return }
            let selfUID = media.resolveAgoraUID(for: credentials?.user_id ?? auth.uid)
            let (token, localUID) = OopzWatchHelper.resolveAgoraExCredentials(
                sign: signRes.sign,
                signPid: signRes.sign_pid,
                fallbackPid: credentials?.pid ?? auth.uid,
                avoidUid1: selfUID,
                avoidUid2: anchorUID
            )
            if !token.isEmpty && !signRes.room_id.isEmpty && localUID > 0 {
                media.selectOopzAgoraWatchEx(
                    streamID: streamKey,
                    publisher: member.user_id,
                    token: token,
                    roomID: signRes.room_id,
                    localUID: localUID,
                    anchorUID: anchorUID
                )
            } else if let directKey = media.screens.first(where: { $0.value == member.user_id || $0.key == member.commonID })?.key {
                media.select(directKey)
            } else {
                self.error = "Oopz 未返回有效的观看屏幕共享凭据"
            }
        } catch {
            guard phase == .listening, connectionID == connID else { return }
            // Fallback to main voice channel video only if that sharer is actually publishing on the main channel.
            if let directKey = media.screens.first(where: {
                !$0.key.hasPrefix("oopz-watch:") && ($0.value == member.user_id || $0.key == member.commonID)
            })?.key {
                notice = "获取独立观看凭据失败，尝试主频道直连"
                media.select(directKey)
            } else {
                self.error = "获取 Oopz 观看凭据失败：\(error.localizedDescription)"
            }
        }
    }

    func confirmPendingStealthJoin(_ pending: PendingStealthJoin) async {
        pendingStealthJoin = nil
        if room?.id != pending.room.id {
            room = pending.room
        }
        await join(pending.channel, watching: pending.publisher, allowLiveAcquire: true)
    }

    func confirmPendingPasswordJoin(_ pending: PendingPasswordJoin, password: String) async {
        pendingPasswordJoin = nil
        if room?.id != pending.room.id {
            room = pending.room
        }
        await join(pending.channel, watching: pending.publisher, allowLiveAcquire: true, password: password)
    }

    func join(_ target: VoiceChannel, watching publisher: String? = nil, allowLiveAcquire: Bool = false, password: String = "") async {
        guard let room, !loading, phase == .idle, resolvingChannelID == nil else { return }
        let stealth = joinInvisible

        if room.platform == .oopz {
            await joinOopz(room: room, target: target, watching: publisher, password: password, stealth: stealth)
            return
        }

        let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = currentUserID

        // Step 1: In stealth mode, resolve local/remote cache BEFORE switching to connecting view
        // so we NEVER flash screens or accidentally send enter_channel/exit_channel.
        var cachedCredential: Credentials?
        if stealth {
            resolvingChannelID = target.id
            let lookup = await TicketResolver.resolveCached(
                user: user, room: room.room_id, channel: target.id,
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
        joinedRawRoomID = room.room_id
        joinedPlatform = .xhh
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
                var live = try await Signal.join(room: room.room_id, channel: target.id, cookie: trimmedCookie, rtcOnly: true)
                let exp = TicketResolver.storeLive(live, room: room.room_id)
                live.source = "短暂取票 · 已退信令"
                live.expireAt = exp
                signalingInChannel = false
                resolved = live
                refreshLocalTickets()
            } else {
                var live = try await Signal.join(room: room.room_id, channel: target.id, cookie: trimmedCookie, rtcOnly: false)
                let exp = TicketResolver.storeLive(live, room: room.room_id)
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

    private func joinOopz(room: VoiceRoom, target: VoiceChannel, watching publisher: String?,
                          password: String, stealth: Bool, forceRefresh: Bool = false) async {
        guard let auth = oopzAuth else {
            error = "请先登录 Oopz 账号"
            return
        }

        // Mirror PC VoiceDesk behavior (MainWindow.Oopz.cs + handlers_oopz.cpp):
        // Oopz stealth reuses 46h cached credentials with zero signaling when available,
        // and otherwise enters directly via enter + immediate quitChannel without a blocking confirmation dialog.
        var cachedCredential: Credentials?
        if stealth && password.isEmpty && !forceRefresh {
            if let local = TicketStore.readOopzTicket(user: auth.uid, area: room.room_id, channel: target.id) {
                cachedCredential = Credentials(
                    session_id: "",
                    channel_id: local.rtc_room_id ?? target.id,
                    user_id: local.rtc_user_id ?? auth.uid,
                    app_id: local.app_id,
                    token: local.token,
                    provider: local.provider,
                    pid: local.pid ?? auth.uid,
                    platform: .oopz,
                    channelExited: true,
                    source: "本机 Oopz 46h 缓存 · 零信令",
                    expireAt: local.expireDate
                )
            } else if target.hasPassword {
                pendingPasswordJoin = PendingPasswordJoin(room: room, channel: target, publisher: publisher)
                return
            }
        } else if target.hasPassword && password.isEmpty {
            pendingPasswordJoin = PendingPasswordJoin(room: room, channel: target, publisher: publisher)
            return
        }

        phase = .connecting
        showVoiceStage = true
        requestedPublisher = publisher
        channel = target
        joinedRoomID = room.id
        joinedRawRoomID = room.room_id
        joinedPlatform = .oopz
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
            } else {
                let res = try await Signal.oopzEnter(auth: auth, areaID: room.room_id, channelID: target.id, password: password, rtcOnly: stealth)
                let expDate = Date(timeIntervalSince1970: TimeInterval(res.expire_at))
                let ticket = Ticket.makeOopz(
                    user: auth.uid, area: room.room_id, channel: target.id,
                    provider: res.provider, app: res.app_id, token: res.token,
                    rtcRoomID: res.room_id, rtcUserID: res.user_id, pid: res.pid, expireAt: expDate
                )
                TicketStore.saveOopzTicket(ticket)
                refreshLocalTickets()

                if stealth && !res.channel_exited {
                    throw VoiceError("Oopz 未确认退出频道信令，已取消加入以保护隐身")
                }
                signalingInChannel = !stealth
                resolved = Credentials(
                    session_id: "",
                    channel_id: res.room_id.isEmpty ? target.id : res.room_id,
                    user_id: res.user_id.isEmpty ? auth.uid : res.user_id,
                    app_id: res.app_id,
                    token: res.token,
                    provider: res.provider,
                    pid: res.pid,
                    platform: .oopz,
                    channelExited: res.channel_exited,
                    source: stealth ? "Oopz 短暂取票 · 已退信令（46h）" : "Oopz 实时 · 信令在线",
                    expireAt: expDate
                )
            }

            waitingForSignal = false
            credentials = resolved
            guard phase == .connecting, connectionID == connID else {
                await finishLeaving()
                return
            }
            registerOopzMemberAliases(from: [target])
            if let pid = resolved.pid, !pid.isEmpty {
                media.registerAlias(commonID: pid, userID: resolved.user_id)
            }
            try media.connect(resolved, invisible: invisible)
            timeout = Task {
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard phase == .connecting, connectionID == connID else { return }
                error = "等待 Oopz RTC 入房确认超时"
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

    // Dedicated 5-second background poller for the connected Oopz area (mirrors PC PollBackgroundOopzAreaAsync),
    // ensuring screen-sharing indicators, member joins/leaves, and commonID aliases update rapidly even if another room is open.
    private func startOopzConnectedPoller() {
        oopzConnectedPoller?.cancel()
        guard let areaID = joinedRawRoomID, let activeChannelID = channel?.id, let connID = connectionID else { return }
        oopzConnectedPoller = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard phase == .listening, joinedPlatform == .oopz, connectionID == connID,
                      let auth = oopzAuth else { return }
                if let snap = try? await Signal.oopzAreaSnapshot(auth: auth, areaID: areaID, priority: .utility) {
                    guard phase == .listening, connectionID == connID, oopzAuth?.uid == auth.uid else { return }
                    let voice = (snap.voice_channels ?? []).map { $0.toVoiceChannel() }
                    registerOopzMemberAliases(from: voice)
                    updateOopzRoomSummary(areaID: areaID, voiceChannels: voice)
                    if let match = voice.first(where: { $0.id == activeChannelID }), channel != match {
                        channel = match
                        watchRequestedScreen()
                    }
                    if room?.id == "oopz:" + areaID {
                        if channels != voice { channels = voice }
                        let groups = snap.groups ?? []
                        if oopzGroups != groups { oopzGroups = groups }
                        let texts = (snap.text_channels ?? []).map { $0.toVoiceChannel() }
                        if oopzTextChannels != texts { oopzTextChannels = texts }
                    }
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
                      joinedPlatform == .xhh,
                      let expireAt = credentials?.expireAt,
                      expireAt.timeIntervalSinceNow < 900,
                      hasRemoteConfigured,
                      let roomID = joinedRawRoomID, let channelID = channel?.id else { continue }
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
        oopzConnectedPoller?.cancel()
        oopzConnectedPoller = nil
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
        let wasSignaling = signalingInChannel
        let prevPlatform = joinedPlatform
        let prevRawRoom = joinedRawRoomID
        let prevChannel = channel?.id
        signalingInChannel = false
        let session = credentials?.session_id
        credentials = nil
        if prevPlatform == .oopz {
            if wasSignaling, let auth = oopzAuth, let areaID = prevRawRoom, let chID = prevChannel {
                await Signal.oopzQuit(auth: auth, areaID: areaID, channelID: chID)
            }
        } else if let session, !session.isEmpty {
            await Signal.leave(session)
        }
        channel = nil
        joinedRoomID = nil
        joinedRawRoomID = nil
        joinedPlatform = .xhh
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
        let raw = media.screens[stream] ?? stream
        let user = raw.hasPrefix("oopz-watch:") ? String(raw.dropFirst("oopz-watch:".count)) : raw
        if let nickname = channel?.members?.first(where: { $0.user_id == user || $0.commonID == user })?.nickname,
           !nickname.isEmpty { return nickname }
        return user
    }
}
