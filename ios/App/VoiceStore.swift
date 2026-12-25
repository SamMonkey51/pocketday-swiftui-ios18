import AVFAudio
import AVFoundation
import CoreVideo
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
    // Always report 480p / 15fps to Heybox HTTP screen-share signaling (matching desktop app),
    // while sending the user's real selected resolution & FPS to VolcEngineRTC.
    private static let heyboxReportedShareResolution = 480
    private static let heyboxReportedShareFPS = 15
    // Desktop-parity periodic account credential renewal policy:
    // - Heybox: 30-day Max-Age cookies renewed every 7 days
    // - Oopz: renew 3 days ahead of signatureNearExpired (or every 3 days if unknown)
    private static let heyboxAutoRenewIntervalSec: Int64 = 7 * 86400
    private static let oopzRenewLeadSec: Int64 = 3 * 86400
    private static let oopzFallbackIntervalSec: Int64 = 3 * 86400
    private static let renewFailureCooldownSec: Int64 = 6 * 3600

    @Published var remember = false {
        didSet {
            if !remember && !TicketStore.remove("cookie") { error = "钥匙串删除失败，请重试" }
            if remember && didLoadRooms { saveLogin() }
        }
    }
    @Published var cookie = "" {
        didSet {
            guard cookie != oldValue else { return }
            if suppressCookieReset { return }
            heyboxAuthGeneration &+= 1
            heyboxRenewFailedUntil = 0
            resetRemoteStatus()
            pendingStealthJoin = nil
            if remember && !TicketStore.remove("cookie") { error = "无法清除旧登录信息" }
            rooms = []
            channels = []
            room = nil
            favorites = []
            didLoadRooms = false
            loadSavedProfile()
            loadHeyboxSavedAt()
            refreshLocalTickets()
        }
    }
    @Published private(set) var accountProfile: AccountProfile?
    @Published private(set) var heyboxCookieSavedAt: Int64 = 0
    @Published private(set) var heyboxRenewBusy = false
    @Published private(set) var oopzRenewBusy = false
    @Published var activeCaptcha: CaptchaChallenge?
    @Published var showLoginSheet = false
    @Published var showOopzLoginSheet = false
    @Published private(set) var oopzAuth: OopzAuthRecord?
    @Published private(set) var didLoadOopzAreas = false
    @Published private(set) var oopzRooms = [VoiceRoom]()
    @Published private(set) var oopzManualRooms = [VoiceRoom]()
    @Published private(set) var channelGroups = [ChannelGroup]()
    @Published private(set) var textChannels = [VoiceChannel]()
    @Published private(set) var oopzAreaMembers = [OopzAreaMember]()
    @Published private(set) var oopzAreaMembersLoading = false
    @Published private(set) var chatMessages = [ChatMessage]()
    @Published private(set) var chatLoading = false
    @Published private(set) var chatSending = false
    @Published private(set) var chatHasMore = false
    @Published private(set) var chatError: String?
    @Published var activeTextChannel: VoiceChannel?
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

    // Heybox local screen sharing (Camera + ReplayKit Broadcast Extension)
    @Published private(set) var localShareMode: LocalShareMode = .none
    @Published var shareQuality: HeyboxShareQuality = {
        let raw = UserDefaults.standard.string(forKey: "heyboxShareQuality") ?? HeyboxShareQuality.p720f30.rawValue
        return HeyboxShareQuality(rawValue: raw) ?? .p720f30
    }() {
        didSet {
            UserDefaults.standard.set(shareQuality.rawValue, forKey: "heyboxShareQuality")
            shareConfigLock.lock()
            activeShareQualityCopy = shareQuality
            shareConfigLock.unlock()
        }
    }
    @Published var shareAudioEnabled: Bool = UserDefaults.standard.object(forKey: "heyboxShareAudioEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(shareAudioEnabled, forKey: "heyboxShareAudioEnabled") }
    }
    @Published private(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published var cameraMirrored: Bool = UserDefaults.standard.object(forKey: "heyboxCameraMirrored") as? Bool ?? false {
        didSet { UserDefaults.standard.set(cameraMirrored, forKey: "heyboxCameraMirrored") }
    }
    @Published private(set) var cameraTorchAvailable = false
    @Published private(set) var cameraTorchOn = false
    @Published var cameraOrientationMode: CameraOrientationMode = {
        let raw = UserDefaults.standard.string(forKey: "heyboxCameraOrientation") ?? CameraOrientationMode.auto.rawValue
        return CameraOrientationMode(rawValue: raw) ?? .auto
    }() {
        didSet { UserDefaults.standard.set(cameraOrientationMode.rawValue, forKey: "heyboxCameraOrientation") }
    }
    @Published private(set) var sharePausedReason: String?
    @Published private(set) var shareResolutionText: String?
    @Published private(set) var shareBusy = false
    @Published var showBroadcastSheet = false
    @Published var pendingStealthShareKind: LocalShareMode?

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
    let cameraCapturer = CameraShareCapturer()
    let broadcastServer = BroadcastIPCServer()

    private struct BroadcastAuthorization {
        let connectionID: UUID
        let expiresAt: Date
        let upgradeSignalingOnConnect: Bool
    }

    private let shareConfigLock = NSLock()
    private var activeShareQualityCopy: HeyboxShareQuality = {
        let raw = UserDefaults.standard.string(forKey: "heyboxShareQuality") ?? HeyboxShareQuality.p720f30.rawValue
        return HeyboxShareQuality(rawValue: raw) ?? .p720f30
    }()
    private var activeShareSource: LocalShareMode = .none
    private var activeShareGeneration: UInt64 = 0
    private var activeMediaPublishID: UInt64 = 0
    private var lastReportedShareDimW = 0
    private var lastReportedShareDimH = 0
    private var lastReportedShareFPS = 0
    private var pendingCameraDimW = 0
    private var pendingCameraDimH = 0
    private var shareOpID: UInt64 = 0
    private var shareLifetimeID: UInt64 = 0
    private var shareAnnounceSeq: UInt64 = 0
    private var shareAnnounceTask: Task<Void, Never>?
    private var heyboxShareSignaled = false
    private var heyboxShareAttempted = false
    private var broadcastAuthorization: BroadcastAuthorization?
    private var activeBroadcastIPCGen: UInt64 = 0
    private var pendingBroadcastIPCGen: UInt64 = 0

    private var credentials: Credentials?
    private var connectionID: UUID?
    private var joinRequestID: UInt64 = 0
    private var joinedRoomSnapshot: VoiceRoom?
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
    private var chatGeneration: UInt64 = 0
    private var lastCaptchaDismissedAt: Date = .distantPast
    private var suppressCookieReset = false
    private var heyboxAuthGeneration: UInt64 = 0
    private var oopzAuthGeneration: UInt64 = 0
    private var heyboxRenewFailedUntil: Int64 = 0
    private var oopzRenewFailedUntil: Int64 = 0

    private static let credentialDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var heyboxCredentialStatusText: String {
        if !remember { return "仅本次有效（开启钥匙串记住后将自动续期）" }
        if heyboxCookieSavedAt > 0 {
            let formatted = Self.credentialDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(heyboxCookieSavedAt)))
            return "长期有效 · 上次续期 \(formatted) · 每 7 天自动续期"
        }
        return "自动续期已开启 · 即将刷新长期凭据"
    }

    var oopzCredentialStatusText: String {
        if let exp = oopzAuth?.signature_near_expired, exp > 0 {
            let renewAt = max(exp - Self.oopzRenewLeadSec, 0)
            let formatted = Self.credentialDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(renewAt)))
            return "长期有效 · 自动续期窗口 \(formatted)"
        }
        if let saved = oopzAuth?.saved_at, saved > 0 {
            let formatted = Self.credentialDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(saved)))
            return "长期有效 · 上次续期 \(formatted) · 自动续期已开启"
        }
        return "自动续期已开启 · 即将刷新长期凭据"
    }

    private func heyboxSavedAtKey(for uid: String) -> String {
        "heybox.cookieSavedAt." + uid
    }

    private func loadHeyboxSavedAt() {
        let uid = currentUserID
        guard !uid.isEmpty else {
            heyboxCookieSavedAt = 0
            return
        }
        heyboxCookieSavedAt = (UserDefaults.standard.object(forKey: heyboxSavedAtKey(for: uid)) as? NSNumber)?.int64Value ?? 0
    }

    private func recordHeyboxSavedAt(uid: String, timestamp: Int64 = Int64(Date().timeIntervalSince1970)) {
        guard !uid.isEmpty else { return }
        UserDefaults.standard.set(timestamp, forKey: heyboxSavedAtKey(for: uid))
        if currentUserID == uid {
            heyboxCookieSavedAt = timestamp
        }
    }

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

    func requestCaptcha(appID: String,
                        mode: CaptchaChallengeMode = .captcha,
                        provider: CaptchaChallengeProvider = .heybox) async -> CaptchaTicket? {
        if let existing = activeCaptcha {
            activeCaptcha = nil
            lastCaptchaDismissedAt = Date()
            existing.finish(nil)
        }
        let elapsed = Date().timeIntervalSince(lastCaptchaDismissedAt)
        if elapsed < 0.55 {
            let waitMS = Int(((0.55 - elapsed) * 1000).rounded(.up))
            if waitMS > 0 {
                try? await Task.sleep(for: .milliseconds(waitMS))
            }
        }
        guard !Task.isCancelled else { return nil }
        if let existing = activeCaptcha {
            activeCaptcha = nil
            lastCaptchaDismissedAt = Date()
            existing.finish(nil)
        }
        return await withCheckedContinuation { continuation in
            activeCaptcha = CaptchaChallenge(appID: appID, mode: mode, provider: provider) { [weak self] ticket in
                self?.activeCaptcha = nil
                self?.lastCaptchaDismissedAt = Date()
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
            recordHeyboxSavedAt(uid: uid)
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
        heyboxAuthGeneration &+= 1
        heyboxRenewFailedUntil = 0
        joinRequestID &+= 1
        resolvingChannelID = nil
        pendingStealthJoin = nil
        if let existing = activeCaptcha {
            activeCaptcha = nil
            existing.finish(nil)
        }
        showLoginSheet = false
        _ = TicketStore.remove("cookie")
        remember = false
        cookie = ""
        heyboxCookieSavedAt = 0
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
        oopzAuthGeneration &+= 1
        oopzRenewFailedUntil = 0
        var merged = record
        if merged.device_id.isEmpty { merged.device_id = oopzDeviceID }
        merged.saved_at = Int64(Date().timeIntervalSince1970)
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

    func applyPassiveOopzSignatureRotation(_ rot: OopzSignatureRotation) {
        guard var cur = oopzAuth,
              cur.uid == rot.uid,
              cur.signature == rot.old_signature,
              !rot.new_signature.isEmpty,
              rot.new_signature != cur.signature else { return }
        cur.signature = rot.new_signature
        cur.saved_at = Int64(Date().timeIntervalSince1970)
        cur.signature_near_expired = nil
        oopzAuth = cur
        oopzRenewFailedUntil = 0
        _ = TicketStore.saveOopzAuth(cur)
    }

    private func shouldAutoRenewHeybox(now: Int64) -> Bool {
        guard remember, !currentUserID.isEmpty,
              !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if heyboxCookieSavedAt <= 0 { return true }
        return (now - heyboxCookieSavedAt) >= Self.heyboxAutoRenewIntervalSec
    }

    private func shouldAutoRenewOopz(now: Int64) -> Bool {
        guard let auth = oopzAuth, !auth.uid.isEmpty, !auth.signature.isEmpty else { return false }
        let nearExp = auth.signature_near_expired ?? 0
        if nearExp > 0 {
            return now >= (nearExp - Self.oopzRenewLeadSec)
        }
        let savedAt = auth.saved_at ?? 0
        if savedAt <= 0 { return true }
        return (now - savedAt) >= Self.oopzFallbackIntervalSec
    }

    func renewHeyboxAccount(manual: Bool = false) async {
        guard !heyboxRenewBusy else { return }
        let snapshotCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshotUID = currentUserID
        guard !snapshotCookie.isEmpty, !snapshotUID.isEmpty else {
            if manual { error = "请先登录小黑盒账号" }
            return
        }
        let startGen = heyboxAuthGeneration
        heyboxRenewBusy = true
        defer { heyboxRenewBusy = false }
        do {
            let res = try await Signal.renewHeyboxCookie(cookie: snapshotCookie)
            guard heyboxAuthGeneration == startGen,
                  cookie.trimmingCharacters(in: .whitespacesAndNewlines) == snapshotCookie,
                  currentUserID == snapshotUID else { return }
            suppressCookieReset = true
            cookie = res.cookie
            suppressCookieReset = false
            if remember {
                _ = TicketStore.save(Data(res.cookie.utf8), id: "cookie")
            }
            recordHeyboxSavedAt(uid: snapshotUID)
            heyboxRenewFailedUntil = 0
            let cleanName = res.nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanAvatar = res.avatar?.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanName.isEmpty || !(cleanAvatar ?? "").isEmpty {
                saveProfile(AccountProfile(user_id: snapshotUID, nickname: cleanName, avatar: cleanAvatar))
            }
            if hasRemoteConfigured {
                let addr = remoteURL
                let key = apiKey
                let syncedCookie = res.cookie
                Task {
                    _ = try? await TicketResolver.syncCookie(address: addr, key: key, user: snapshotUID, cookie: syncedCookie)
                }
            }
            if manual {
                notice = "已续期小黑盒账号凭据（有效期已刷新）"
            }
        } catch {
            heyboxRenewFailedUntil = Int64(Date().timeIntervalSince1970) + Self.renewFailureCooldownSec
            if manual {
                self.error = "续期小黑盒凭据失败：\(error.localizedDescription)"
            }
        }
    }

    func renewOopzAccount(manual: Bool = false) async {
        guard !oopzRenewBusy else { return }
        guard let snapshot = oopzAuth, !snapshot.uid.isEmpty, !snapshot.signature.isEmpty else {
            if manual { error = "请先登录 Oopz 账号" }
            return
        }
        let startGen = oopzAuthGeneration
        oopzRenewBusy = true
        defer { oopzRenewBusy = false }
        do {
            let res = try await Signal.oopzAutoLogin(auth: snapshot)
            guard oopzAuthGeneration == startGen,
                  var cur = oopzAuth,
                  cur.uid == snapshot.uid,
                  cur.signature == snapshot.signature else { return }
            cur.signature = res.signature
            cur.saved_at = Int64(Date().timeIntervalSince1970)
            if let exp = res.signature_near_expired, exp > 0 {
                cur.signature_near_expired = exp
            } else {
                cur.signature_near_expired = nil
            }
            if let n = res.nickname, !n.isEmpty { cur.nickname = n }
            if let a = res.avatar, !a.isEmpty { cur.avatar = a }
            if let c = res.common_id, !c.isEmpty { cur.common_id = c }
            if let s = res.stealth { cur.stealth = s }
            oopzAuth = cur
            oopzRenewFailedUntil = 0
            _ = TicketStore.saveOopzAuth(cur)
            if manual {
                notice = "已续期 Oopz 账号凭据"
            }
        } catch {
            oopzRenewFailedUntil = Int64(Date().timeIntervalSince1970) + Self.renewFailureCooldownSec
            if manual {
                self.error = "续期 Oopz 凭据失败：\(error.localizedDescription)"
            }
        }
    }

    func autoRenewCredentialsIfNeeded() async {
        let now = Int64(Date().timeIntervalSince1970)
        if shouldAutoRenewHeybox(now: now) && now >= heyboxRenewFailedUntil {
            await renewHeyboxAccount(manual: false)
        }
        if shouldAutoRenewOopz(now: now) && now >= oopzRenewFailedUntil {
            await renewOopzAccount(manual: false)
        }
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
        oopzAuthGeneration &+= 1
        oopzRenewFailedUntil = 0
        joinRequestID &+= 1
        pendingPasswordJoin = nil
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

    func selectTextChannel(_ channel: VoiceChannel, in targetRoom: VoiceRoom) async {
        chatGeneration &+= 1
        activeTextChannel = channel
        chatMessages = []
        chatHasMore = false
        chatError = nil
        await loadChatMessages(room: targetRoom, channel: channel)
    }

    func loadChatMessages(room targetRoom: VoiceRoom, channel targetChannel: VoiceChannel,
                          beforeCursor: String = "", silent: Bool = false) async {
        if silent {
            if chatLoading { return }
        } else {
            if chatLoading && !beforeCursor.isEmpty { return }
        }
        let gen = chatGeneration
        let isInitialOrRefresh = beforeCursor.isEmpty
        if !silent {
            chatLoading = true
            if isInitialOrRefresh { chatError = nil }
        }
        defer {
            if !silent { chatLoading = false }
        }
        do {
            let incoming: [ChatMessage]
            if targetRoom.platform == .oopz {
                guard let auth = oopzAuth else {
                    if !silent { chatError = "请先登录 Oopz 账号" }
                    return
                }
                let res = try await Signal.oopzChatMessages(
                    auth: auth,
                    areaID: targetRoom.room_id,
                    channelID: targetChannel.id,
                    beforeID: beforeCursor,
                    size: 40,
                    priority: silent ? .utility : .userInitiated
                )
                guard oopzAuth?.uid == auth.uid else { return }
                incoming = (res.messages ?? []).map { $0.toChatMessage() }
            } else {
                let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedCookie.isEmpty else {
                    if !silent { chatError = "请先登录小黑盒账号" }
                    return
                }
                let res = try await Signal.heyboxChatMessages(
                    room: targetRoom.room_id,
                    channel: targetChannel.id,
                    cookie: trimmedCookie,
                    beforeSeq: beforeCursor,
                    limit: 40,
                    priority: silent ? .utility : .userInitiated
                )
                guard cookie.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedCookie else { return }
                incoming = res.messages ?? []
            }

            guard chatGeneration == gen,
                  room?.id == targetRoom.id,
                  activeTextChannel?.id == targetChannel.id else { return }

            chatError = nil
            let uniqueIncoming = deduplicateChatMessages(incoming)
            if isInitialOrRefresh {
                if silent && !chatMessages.isEmpty {
                    let merged = mergeLiveChatMessages(existing: chatMessages, incoming: uniqueIncoming)
                    if merged != chatMessages {
                        chatMessages = merged
                    }
                } else {
                    if chatMessages != uniqueIncoming {
                        chatMessages = uniqueIncoming
                    }
                    chatHasMore = incoming.count >= 40
                }
            } else {
                let existingIDs = Set(chatMessages.map(\.id))
                let prepended = uniqueIncoming.filter { !existingIDs.contains($0.id) }
                if !prepended.isEmpty {
                    chatMessages = prepended + chatMessages
                }
                chatHasMore = incoming.count >= 40 && !prepended.isEmpty
            }
        } catch {
            guard chatGeneration == gen,
                  room?.id == targetRoom.id,
                  activeTextChannel?.id == targetChannel.id else { return }
            if !silent {
                chatError = "读取频道消息失败：\(error.localizedDescription)"
            }
        }
    }

    private func deduplicateChatMessages(_ list: [ChatMessage]) -> [ChatMessage] {
        var result = [ChatMessage]()
        result.reserveCapacity(list.count)
        var indexByID = [String: Int]()
        for item in list {
            if let idx = indexByID[item.id] {
                result[idx] = item
            } else {
                indexByID[item.id] = result.count
                result.append(item)
            }
        }
        return result
    }

    private func mergeLiveChatMessages(existing: [ChatMessage], incoming: [ChatMessage]) -> [ChatMessage] {
        guard !incoming.isEmpty else { return existing }
        var byID = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var result = [ChatMessage]()
        result.reserveCapacity(existing.count + incoming.count)
        for old in existing {
            if let updated = byID.removeValue(forKey: old.id) {
                result.append(updated)
            } else {
                result.append(old)
            }
        }
        // Append genuinely newer messages in incoming chronological order.
        for item in incoming where byID[item.id] != nil {
            result.append(item)
            byID.removeValue(forKey: item.id)
        }
        return result
    }

    func sendChatMessage(room targetRoom: VoiceRoom, channel targetChannel: VoiceChannel,
                         content: String, replyID: String = "") async -> Bool {
        guard !chatSending else { return false }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        chatSending = true
        defer { chatSending = false }
        do {
            if targetRoom.platform == .oopz {
                guard let auth = oopzAuth else {
                    error = "请先登录 Oopz 账号"
                    return false
                }
                _ = try await Signal.oopzChatSend(
                    auth: auth,
                    areaID: targetRoom.room_id,
                    channelID: targetChannel.id,
                    content: trimmed,
                    replyID: replyID
                )
            } else {
                let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedCookie.isEmpty else {
                    error = "请先登录小黑盒账号"
                    return false
                }
                _ = try await Signal.heyboxChatSend(
                    room: targetRoom.room_id,
                    channel: targetChannel.id,
                    channelType: targetChannel.channelType > 0 ? targetChannel.channelType : 1,
                    cookie: trimmedCookie,
                    content: trimmed,
                    replyID: replyID
                )
            }
            await loadChatMessages(room: targetRoom, channel: targetChannel, silent: true)
            return true
        } catch {
            self.error = "发送消息失败：\(error.localizedDescription)"
            return false
        }
    }

    func recallChatMessage(room targetRoom: VoiceRoom, message msg: ChatMessage) async {
        do {
            if targetRoom.platform == .oopz {
                guard let auth = oopzAuth else { return }
                try await Signal.oopzChatRecall(
                    auth: auth,
                    areaID: msg.room_id.isEmpty ? targetRoom.room_id : msg.room_id,
                    channelID: msg.channel_id,
                    messageID: msg.msg_id,
                    timestampMS: msg.send_time_ms
                )
            } else {
                let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedCookie.isEmpty else { return }
                let revokeID = msg.msg_id.isEmpty ? (msg.im_seq ?? "") : msg.msg_id
                try await Signal.heyboxChatRevoke(
                    room: msg.room_id.isEmpty ? targetRoom.room_id : msg.room_id,
                    channel: msg.channel_id,
                    cookie: trimmedCookie,
                    messageID: revokeID
                )
            }
            if let ch = activeTextChannel, ch.id == msg.channel_id {
                await loadChatMessages(room: targetRoom, channel: ch, silent: true)
            }
            notice = "已撤回消息"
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
                                             rtcRoomID: res.room_id, rtcUserID: res.user_id, pid: res.pid,
                                             expireAt: expDate, rtcJoinUserID: res.join_user_id)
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
                                                 rtcRoomID: res.room_id, rtcUserID: res.user_id, pid: res.pid,
                                                 expireAt: expDate, rtcJoinUserID: res.join_user_id)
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
        if cookie.isEmpty, let data = TicketStore.read("cookie"), let saved = String(data: data, encoding: .utf8) {
            cookie = saved
            remember = true
            await discover()
        }
        Task { await self.autoRenewCredentialsIfNeeded() }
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
                        if channelGroups != updatedGroups { channelGroups = updatedGroups }
                        if textChannels != updatedText { textChannels = updatedText }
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
                    let snap = try await Signal.heyboxRoomSnapshot(in: selectedRoom.room_id, cookie: account.trimmingCharacters(in: .whitespacesAndNewlines), priority: .utility)
                    let updated = snap.voice_channels ?? []
                    let updatedGroups = snap.groups ?? []
                    let updatedText = snap.text_channels ?? []
                    guard cookie == account, room?.id == selectedRoom.id, !loading, connectionID == connID else { return }
                    if channels != updated { channels = updated }
                    if channelGroups != updatedGroups { channelGroups = updatedGroups }
                    if textChannels != updatedText { textChannels = updatedText }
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
        Signal.onOopzSignatureRotated = { [weak self] rot in
            self?.applyPassiveOopzSignatureRotation(rot)
        }
        picture.failure = { [weak self] in self?.error = $0 }
        media.micStopped = { [weak self] in self?.mic = false }
        media.screenShareStopped = { [weak self] reason in
            guard let self else { return }
            self.notice = reason
            Task { await self.stopHeyboxLocalShare(stopExtension: true) }
        }
        media.screenAudioStopped = { [weak self] reason in
            guard let self else { return }
            self.notice = reason
            if self.shareAudioEnabled {
                self.shareAudioEnabled = false
                if self.localShareMode == .screen {
                    self.broadcastServer.updateConfig(self.shareQuality.broadcastConfig(shareAudio: false))
                }
            }
        }
        setupHeyboxLocalShareCallbacks()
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
        let sameRoom = (room?.id == choice.id)
        let prevTextChannelID = sameRoom ? activeTextChannel?.id : nil
        rosterStale = false
        room = choice
        if !sameRoom {
            chatGeneration &+= 1
            channels = []
            channelGroups = []
            textChannels = []
            oopzAreaMembers = []
            chatMessages = []
            chatHasMore = false
            chatError = nil
            activeTextChannel = nil
        }
        refreshLocalTickets()
        do {
            if choice.platform == .oopz {
                guard let auth = oopzAuth else { throw VoiceError("请先登录 Oopz 账号") }
                let snap = try await Signal.oopzAreaSnapshot(auth: auth, areaID: choice.room_id)
                let voice = (snap.voice_channels ?? []).map { $0.toVoiceChannel() }
                let texts = (snap.text_channels ?? []).map { $0.toVoiceChannel() }
                channels = voice
                channelGroups = snap.groups ?? []
                textChannels = texts
                if let prevID = prevTextChannelID, let kept = texts.first(where: { $0.id == prevID }) {
                    activeTextChannel = kept
                }
                updateOopzRoomSummary(areaID: choice.room_id, voiceChannels: voice)
                registerOopzMemberAliases(from: voice)
                Task { await self.loadOopzAreaMembers(areaID: choice.room_id) }
            } else {
                let snap = try await Signal.heyboxRoomSnapshot(in: choice.room_id, cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
                let voice = snap.voice_channels ?? []
                let texts = snap.text_channels ?? []
                channels = voice
                channelGroups = snap.groups ?? []
                textChannels = texts
                if let prevID = prevTextChannelID, let kept = texts.first(where: { $0.id == prevID }) {
                    activeTextChannel = kept
                }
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
            let selfUID = media.resolveAgoraUID(for: credentials?.join_user_id ?? credentials?.pid ?? credentials?.user_id ?? auth.uid)
            let mainRtcRoom = (credentials?.channel_id.isEmpty == false) ? credentials!.channel_id : ch.id
            let sameAsMain = (signRes.room_id == mainRtcRoom)
            let (token, localUID) = OopzWatchHelper.resolveAgoraExCredentials(
                sign: signRes.sign,
                signPid: signRes.sign_pid,
                fallbackPid: credentials?.pid ?? auth.uid,
                avoidUid1: sameAsMain ? selfUID : 0,
                avoidUid2: anchorUID,
                signBoundUID: signRes.sign_bound_uid ?? "",
                signPidBoundUID: signRes.sign_pid_bound_uid ?? "",
                sameChannelAsMain: sameAsMain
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
        await joinRoom(pending.room, channel: pending.channel, watching: pending.publisher, allowLiveAcquire: true)
    }

    func confirmPendingPasswordJoin(_ pending: PendingPasswordJoin, password: String) async {
        pendingPasswordJoin = nil
        await joinRoom(pending.room, channel: pending.channel, watching: pending.publisher, allowLiveAcquire: true, password: password)
    }

    func join(_ target: VoiceChannel, watching publisher: String? = nil, allowLiveAcquire: Bool = false, password: String = "") async {
        guard let room else { return }
        await joinRoom(room, channel: target, watching: publisher, allowLiveAcquire: allowLiveAcquire, password: password)
    }

    private func joinRoom(_ targetRoom: VoiceRoom, channel target: VoiceChannel,
                          watching publisher: String? = nil, allowLiveAcquire: Bool = false,
                          password: String = "", stealthOverride: Bool? = nil,
                          expectedAccountID: String? = nil, ignoreLoading: Bool = false) async {
        guard (ignoreLoading || !loading), phase == .idle, resolvingChannelID == nil else { return }
        let stealth = stealthOverride ?? joinInvisible

        if targetRoom.platform == .oopz {
            if let expected = expectedAccountID, !expected.isEmpty, oopzAuth?.uid != expected { return }
            await joinOopz(room: targetRoom, target: target, watching: publisher, password: password, stealth: stealth)
            return
        }

        let trimmedCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = currentUserID
        if let expected = expectedAccountID, !expected.isEmpty, user != expected { return }

        joinRequestID &+= 1
        let reqID = joinRequestID

        // Step 1: In stealth mode, resolve local/remote cache BEFORE switching to connecting view
        // so we NEVER flash screens or accidentally send enter_channel/exit_channel.
        var cachedCredential: Credentials?
        if stealth {
            resolvingChannelID = target.id
            let lookup = await TicketResolver.resolveCached(
                user: user, room: targetRoom.room_id, channel: target.id,
                address: remoteURL, key: apiKey
            )
            if joinRequestID == reqID {
                resolvingChannelID = nil
            }
            guard joinRequestID == reqID, phase == .idle,
                  currentUserID == user,
                  cookie.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedCookie else {
                return
            }
            switch lookup {
            case .hit(let cred):
                cachedCredential = cred
                refreshLocalTickets()
            case .remoteFailed(let reason):
                error = "远端凭据拉取失败（\(reason)）。已拦截黑盒信令以保护隐身，请检查远端服务连接。"
                return
            case .miss:
                if !allowLiveAcquire && (strictStealth || target.count > 0) {
                    pendingStealthJoin = PendingStealthJoin(room: targetRoom, channel: target, publisher: publisher)
                    return
                }
            }
        }

        phase = .connecting
        showVoiceStage = true
        requestedPublisher = publisher
        channel = target
        joinedRoomSnapshot = targetRoom
        joinedRoomID = targetRoom.id
        joinedRawRoomID = targetRoom.room_id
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
                var live = try await Signal.join(room: targetRoom.room_id, channel: target.id, cookie: trimmedCookie, rtcOnly: true)
                let exp = TicketResolver.storeLive(live, room: targetRoom.room_id)
                live.source = "短暂取票 · 已退信令"
                live.expireAt = exp
                signalingInChannel = false
                resolved = live
                refreshLocalTickets()
            } else {
                var live = try await Signal.join(room: targetRoom.room_id, channel: target.id, cookie: trimmedCookie, rtcOnly: false)
                let exp = TicketResolver.storeLive(live, room: targetRoom.room_id)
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
                var joinID = local.rtc_join_user_id ?? ""
                var resolvedPID = local.pid ?? auth.uid
                if joinID.isEmpty, (local.provider ?? "").lowercased() == "agora", local.token.hasPrefix("007") {
                    let extracted = await Signal.oopzTokenUID(token: local.token)
                    if !extracted.isEmpty {
                        joinID = extracted
                        resolvedPID = extracted
                    }
                }
                cachedCredential = Credentials(
                    session_id: "",
                    channel_id: local.rtc_room_id ?? target.id,
                    user_id: local.rtc_user_id ?? auth.uid,
                    app_id: local.app_id,
                    token: local.token,
                    provider: local.provider,
                    pid: resolvedPID,
                    join_user_id: joinID.isEmpty ? nil : joinID,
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
        joinedRoomSnapshot = room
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
                if stealth && !res.channel_exited {
                    throw VoiceError("Oopz 未确认退出频道信令，已取消加入以保护隐身")
                }
                let expDate = Date(timeIntervalSince1970: TimeInterval(res.expire_at))
                let ticket = Ticket.makeOopz(
                    user: auth.uid, area: room.room_id, channel: target.id,
                    provider: res.provider, app: res.app_id, token: res.token,
                    rtcRoomID: res.room_id, rtcUserID: res.user_id, pid: res.pid,
                    expireAt: expDate, rtcJoinUserID: res.join_user_id
                )
                TicketStore.saveOopzTicket(ticket)
                refreshLocalTickets()

                signalingInChannel = !stealth
                resolved = Credentials(
                    session_id: "",
                    channel_id: res.room_id.isEmpty ? target.id : res.room_id,
                    user_id: res.user_id.isEmpty ? auth.uid : res.user_id,
                    app_id: res.app_id,
                    token: res.token,
                    provider: res.provider,
                    pid: res.pid,
                    join_user_id: res.join_user_id,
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
                let isLeadingZeroString = pid.count > 1 && pid.first == "0" && pid.allSatisfy(\.isNumber)
                if !isLeadingZeroString {
                    media.registerAlias(commonID: pid, userID: resolved.user_id)
                }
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
                        if channelGroups != groups { channelGroups = groups }
                        let texts = (snap.text_channels ?? []).map { $0.toVoiceChannel() }
                        if textChannels != texts { textChannels = texts }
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
                      let connID = connectionID,
                      let expireAt = credentials?.expireAt,
                      expireAt.timeIntervalSinceNow < 900,
                      hasRemoteConfigured,
                      let roomID = joinedRawRoomID, let channelID = channel?.id else { continue }
                let expectedUser = currentUserID
                if let fresh = await TicketResolver.fetchRemoteCredential(address: remoteURL, key: apiKey,
                                                                          user: expectedUser, room: roomID, channel: channelID),
                   let freshExp = fresh.expireDate, freshExp.timeIntervalSinceNow > 1800 {
                    guard !Task.isCancelled, phase == .listening, !signalingInChannel,
                          joinedPlatform == .xhh, connectionID == connID,
                          currentUserID == expectedUser, joinedRawRoomID == roomID,
                          channel?.id == channelID else { continue }
                    let normalized = Ticket.make(user: fresh.user_id, room: fresh.room_id, channel: fresh.channel_id,
                                                 app: fresh.app_id, token: fresh.token, expireAt: freshExp)
                    TicketStore.saveTicket(normalized)
                    credentials?.expireAt = freshExp
                    refreshLocalTickets()
                    notice = "已同步远端新缓存凭据（下次重连生效）"
                }
            }
        }
    }

    private func scheduleReconnect() {
        let fallbackRoom = joinedRoomSnapshot ?? joinedRoomID.flatMap { findRoom(by: $0) }
        guard let target = channel, let targetRoom = fallbackRoom, phase == .listening else {
            error = "连接已断开，请重新进入"
            Task { await leave() }
            return
        }
        let publisher = media.selected.flatMap { media.screens[$0] } ?? requestedPublisher
        let wasMuted = muted
        let wasSignaling = signalingInChannel
        let wasStealth = invisible
        let sound = media.sharedSound
        let expectedAccount = (targetRoom.platform == .oopz) ? (oopzAuth?.uid ?? "") : currentUserID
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
            // Reconnect against the exact joined room snapshot and stealth mode, never the browsed room/toggle.
            // In stealth mode, NEVER allow live enter/exit during auto-reconnect.
            await joinRoom(
                targetRoom,
                channel: target,
                watching: publisher,
                allowLiveAcquire: wasSignaling,
                password: "",
                stealthOverride: wasStealth,
                expectedAccountID: expectedAccount,
                ignoreLoading: true
            )
            if wasMuted && credentials != nil {
                do { try media.setMuted(true); muted = true }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    func leave() async {
        joinRequestID &+= 1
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
        joinRequestID &+= 1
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
        tearDownHeyboxLocalShareOnLeave()
        stopPlaybackControls()
        await media.disconnectAsync()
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
        joinedRoomSnapshot = nil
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
                try await media.becomeVisibleAsync()
                guard phase == .listening, connectionID == connID else { return }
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

    // MARK: - Heybox Local Screen Sharing (Camera + ReplayKit)

    func handleForegroundResume() {
        media.handleForegroundResume()
        if localShareMode == .camera {
            cameraCapturer.resumeIfNeeded()
        }
        Task { await self.autoRenewCredentialsIfNeeded() }
    }

    private func setupHeyboxLocalShareCallbacks() {
        let handleFrame: (CVPixelBuffer, CMTime, UInt16, LocalShareMode, UInt64) -> Void = { [weak self] pb, ts, rot, source, gen in
            guard let self else { return }
            let srcW = CVPixelBufferGetWidth(pb)
            let srcH = CVPixelBufferGetHeight(pb)
            let dispW = (rot == 90 || rot == 270) ? srcH : srcW
            let dispH = (rot == 90 || rot == 270) ? srcW : srcH

            self.shareConfigLock.lock()
            guard self.activeShareSource == source, self.activeShareGeneration == gen else {
                self.shareConfigLock.unlock()
                return
            }
            let quality = self.activeShareQualityCopy
            let scaled = BroadcastOrientation.scaledEvenDimensions(
                width: dispW, height: dispH,
                maxLongEdge: quality.longEdge, maxShortEdge: quality.shortEdge
            )
            if self.activeMediaPublishID == 0 {
                // Capture first frame's exact orientation/dimensions before publishStream so
                // setVideoEncoderConfig is called once with final dimensions (matching desktop).
                if source == .camera && self.pendingCameraDimW == 0 {
                    self.pendingCameraDimW = scaled.width
                    self.pendingCameraDimH = scaled.height
                }
                self.shareConfigLock.unlock()
                return
            }
            let publishID = self.activeMediaPublishID
            self.shareConfigLock.unlock()

            self.media.pushExternalScreenVideoFrame(pb, timestamp: ts, quality: quality, rotationDegrees: rot, publishID: publishID)

            self.shareConfigLock.lock()
            let stillSame = (self.activeShareSource == source && self.activeShareGeneration == gen)
            let changed = stillSame && (scaled.width != self.lastReportedShareDimW ||
                                        scaled.height != self.lastReportedShareDimH ||
                                        quality.fps != self.lastReportedShareFPS)
            if changed {
                self.lastReportedShareDimW = scaled.width
                self.lastReportedShareDimH = scaled.height
                self.lastReportedShareFPS = quality.fps
            }
            self.shareConfigLock.unlock()
            if changed {
                let text = "\(scaled.width)×\(scaled.height) · \(quality.fps)fps"
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.localShareMode == source else { return }
                    self.shareResolutionText = text
                }
            }
        }

        cameraCapturer.onVideoFrame = { pb, ts, gen in
            handleFrame(pb, ts, 0, .camera, gen)
        }
        cameraCapturer.onInterrupted = { [weak self] reason, gen in
            Task { @MainActor [weak self] in
                guard let self, self.localShareMode == .camera else { return }
                self.shareConfigLock.lock()
                let matches = (self.activeShareSource == .camera && self.activeShareGeneration == gen)
                self.shareConfigLock.unlock()
                guard matches else { return }
                self.sharePausedReason = reason
            }
        }
        cameraCapturer.onError = { [weak self] message, gen in
            Task { @MainActor [weak self] in
                guard let self, self.localShareMode == .camera else { return }
                self.shareConfigLock.lock()
                let matches = (self.activeShareSource == .camera && self.activeShareGeneration == gen)
                self.shareConfigLock.unlock()
                guard matches else { return }
                self.error = message
                await self.stopHeyboxLocalShare(stopExtension: true)
            }
        }
        cameraCapturer.onTorchAvailabilityChanged = { [weak self] available, isOn in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cameraTorchAvailable = available
                self.cameraTorchOn = isOn
            }
        }

        broadcastServer.shouldAcceptConnection = { [weak self] in
            guard let self else { return .reject("VoiceDesk 当前不可用。") }
            guard self.phase == .listening, self.joinedPlatform == .xhh, let connID = self.connectionID else {
                return .reject("请先在 VoiceDesk 中加入一个黑盒语音频道。")
            }
            guard !self.shareBusy else {
                return .reject("VoiceDesk 正在切换共享状态，请稍后再试。")
            }
            guard let auth = self.broadcastAuthorization,
                  auth.connectionID == connID,
                  auth.expiresAt > Date() else {
                return .reject("请先在 VoiceDesk 黑盒频道中点击「录屏共享」并确认后再开始。")
            }
            return .accept(self.shareQuality.broadcastConfig(shareAudio: self.shareAudioEnabled))
        }

        broadcastServer.onBroadcastConnected = { [weak self] ipcGen in
            Task { @MainActor [weak self] in
                await self?.handleBroadcastConnected(ipcGen: ipcGen)
            }
        }

        broadcastServer.onBroadcastEnded = { [weak self] ipcGen in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pendingBroadcastIPCGen == ipcGen {
                    self.pendingBroadcastIPCGen = 0
                }
                guard self.localShareMode == .screen, self.activeBroadcastIPCGen == ipcGen else { return }
                await self.stopHeyboxLocalShare(stopExtension: false)
                self.notice = "系统录屏共享已停止"
            }
        }

        broadcastServer.onBroadcastPaused = { [weak self] paused, ipcGen in
            Task { @MainActor [weak self] in
                guard let self, self.localShareMode == .screen, self.activeBroadcastIPCGen == ipcGen else { return }
                self.sharePausedReason = paused ? "系统录屏已暂停" : nil
            }
        }

        broadcastServer.onVideoFrame = { [weak self] pb, ts, rot, ipcGen in
            guard let self else { return }
            self.shareConfigLock.lock()
            let currentGen = self.activeShareGeneration
            let matches = (self.activeShareSource == .screen && self.activeBroadcastIPCGen == ipcGen)
            self.shareConfigLock.unlock()
            guard matches else { return }
            handleFrame(pb, ts, rot, .screen, currentGen)
        }

        broadcastServer.onAudioFrame = { [weak self] pcm, ipcGen in
            guard let self else { return }
            self.shareConfigLock.lock()
            let matches = (self.activeShareSource == .screen && self.activeBroadcastIPCGen == ipcGen && self.activeMediaPublishID != 0)
            let publishID = self.activeMediaPublishID
            self.shareConfigLock.unlock()
            guard matches else { return }
            self.media.pushExternalScreenAudioFrame(pcm, publishID: publishID)
        }
    }

    private func handleBroadcastConnected(ipcGen: UInt64) async {
        guard phase == .listening, joinedPlatform == .xhh, let connID = connectionID,
              broadcastServer.isCurrentClient(ipcGen) else {
            broadcastServer.stopActiveBroadcast(reason: "当前未在黑盒语音频道中。")
            return
        }
        let auth = broadcastAuthorization
        // Consume single-use authorization immediately upon connection.
        broadcastAuthorization = nil
        guard let auth, auth.connectionID == connID, auth.expiresAt > Date() else {
            broadcastServer.stopActiveBroadcast(reason: "录屏共享授权已失效，请重新点击「录屏共享」。")
            return
        }

        shareOpID &+= 1
        let opID = shareOpID
        pendingBroadcastIPCGen = ipcGen
        shareBusy = true
        defer {
            if self.pendingBroadcastIPCGen == ipcGen { self.pendingBroadcastIPCGen = 0 }
            if self.shareOpID == opID { self.shareBusy = false }
        }

        let accountUID = currentUserID
        if localShareMode == .camera {
            await stopHeyboxLocalShare(stopExtension: false, preservePendingIPCGen: true)
            guard phase == .listening, connectionID == connID, currentUserID == accountUID,
                  self.shareOpID == opID, self.pendingBroadcastIPCGen == ipcGen,
                  broadcastServer.isCurrentClient(ipcGen) else {
                if broadcastServer.isCurrentClient(ipcGen) {
                    broadcastServer.stopActiveBroadcast(reason: "语音频道状态已变更。")
                }
                return
            }
        }

        do {
            var forceVisibleReconnect = false
            if auth.upgradeSignalingOnConnect && !signalingInChannel {
                forceVisibleReconnect = try await ensureHeyboxSignalingForShare(
                    expectedConnID: connID,
                    expectedUserID: accountUID,
                    expectedOpID: opID,
                    expectedIPCGen: ipcGen
                )
            }
            // Re-validate BOTH channel state AND live ReplayKit IPC connection after await so a mid-handshake disconnect never publishes a ghost share.
            guard phase == .listening, connectionID == connID, currentUserID == accountUID,
                  self.shareOpID == opID, self.pendingBroadcastIPCGen == ipcGen,
                  broadcastServer.isCurrentClient(ipcGen) else {
                if broadcastServer.isCurrentClient(ipcGen) {
                    broadcastServer.stopActiveBroadcast(reason: "语音频道状态已变更。")
                }
                return
            }
            try await ensureHeyboxVisibleRTCForShare(
                expectedConnID: connID,
                expectedUserID: accountUID,
                expectedOpID: opID,
                expectedIPCGen: ipcGen,
                forceReconnect: forceVisibleReconnect
            )
            let (publishID, actualAudio) = try media.startHeyboxScreenPublish(quality: shareQuality, includeAudio: shareAudioEnabled)
            if shareAudioEnabled != actualAudio {
                shareAudioEnabled = actualAudio
                broadcastServer.updateConfig(shareQuality.broadcastConfig(shareAudio: actualAudio))
            }

            shareConfigLock.lock()
            activeShareGeneration &+= 1
            activeShareSource = .screen
            activeBroadcastIPCGen = ipcGen
            activeMediaPublishID = publishID
            lastReportedShareDimW = 0
            lastReportedShareDimH = 0
            lastReportedShareFPS = 0
            shareConfigLock.unlock()

            shareLifetimeID &+= 1
            localShareMode = .screen
            showBroadcastSheet = false
            sharePausedReason = nil
            shareResolutionText = shareQuality.label
            notice = "已开始黑盒录屏共享"
            scheduleHeyboxScreenShareAnnounce(connID: connID, lifetimeID: shareLifetimeID)
        } catch {
            if broadcastServer.isCurrentClient(ipcGen) {
                broadcastServer.stopActiveBroadcast(reason: error.localizedDescription)
            }
            if !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
    }

    func requestHeyboxLocalShare(_ kind: LocalShareMode) {
        guard phase == .listening, joinedPlatform == .xhh, !shareBusy, kind != .none else { return }
        if !signalingInChannel {
            pendingStealthShareKind = kind
            return
        }
        Task {
            switch kind {
            case .camera:
                await startHeyboxCameraShare(upgradeSignaling: false)
            case .screen:
                await prepareHeyboxScreenBroadcast(upgradeSignaling: false)
            case .none:
                break
            }
        }
    }

    func confirmStealthShare(kind: LocalShareMode, upgradeSignaling: Bool) async {
        pendingStealthShareKind = nil
        switch kind {
        case .camera:
            await startHeyboxCameraShare(upgradeSignaling: upgradeSignaling)
        case .screen:
            await prepareHeyboxScreenBroadcast(upgradeSignaling: upgradeSignaling)
        case .none:
            break
        }
    }

    func refreshPendingBroadcastWindow() {
        guard phase == .listening, joinedPlatform == .xhh, let connID = connectionID,
              let auth = broadcastAuthorization, auth.connectionID == connID else { return }
        if case .success = broadcastServer.startListening(ttlSeconds: 90) {
            broadcastAuthorization = BroadcastAuthorization(
                connectionID: connID,
                expiresAt: Date().addingTimeInterval(90),
                upgradeSignalingOnConnect: auth.upgradeSignalingOnConnect
            )
        }
    }

    func cancelPendingBroadcastSheetIfNotConnected() {
        if localShareMode != .screen && !broadcastServer.isBroadcastConnected {
            broadcastAuthorization = nil
            broadcastServer.stopListening()
        }
    }

    @discardableResult
    private func ensureHeyboxSignalingForShare(expectedConnID: UUID, expectedUserID: String,
                                               expectedOpID: UInt64, expectedIPCGen: UInt64? = nil) async throws -> Bool {
        guard phase == .listening, joinedPlatform == .xhh, connectionID == expectedConnID,
              currentUserID == expectedUserID, shareOpID == expectedOpID, !signalingInChannel else { return false }
        if let ipcGen = expectedIPCGen {
            guard pendingBroadcastIPCGen == ipcGen, broadcastServer.isCurrentClient(ipcGen) else {
                throw CancellationError()
            }
        }
        guard let roomID = joinedRawRoomID, let chID = channel?.id else {
            throw VoiceError("当前频道信息缺失，无法建立共享信令")
        }
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VoiceError("公开频道共享需要有效的黑盒账号 Cookie")
        }
        var live = try await Signal.join(room: roomID, channel: chID, cookie: trimmed, rtcOnly: false)
        let ipcStillAlive = expectedIPCGen.map { pendingBroadcastIPCGen == $0 && broadcastServer.isCurrentClient($0) } ?? true
        guard phase == .listening, joinedPlatform == .xhh,
              connectionID == expectedConnID, currentUserID == expectedUserID,
              shareOpID == expectedOpID, ipcStillAlive,
              joinedRawRoomID == roomID, channel?.id == chID else {
            if !live.session_id.isEmpty { await Signal.leave(live.session_id) }
            throw CancellationError()
        }
        let exp = TicketResolver.storeLive(live, room: roomID)
        live.source = "本机实时 · 信令在线"
        live.expireAt = exp
        let prevCred = credentials
        credentials = live
        signalingInChannel = true
        refreshLocalTickets()
        credentialWatcher?.cancel()
        credentialWatcher = nil
        if !live.session_id.isEmpty {
            startSignalMonitor(sessionID: live.session_id)
        }

        let sameIdentity = (prevCred?.app_id == live.app_id &&
                            prevCred?.channel_id == live.channel_id &&
                            prevCred?.user_id == live.user_id)
        if sameIdentity {
            let updRC = media.updateVolcToken(live.token)
            return updRC != 0
        }
        return true
    }

    private func ensureHeyboxVisibleRTCForShare(expectedConnID: UUID, expectedUserID: String,
                                                expectedOpID: UInt64, expectedIPCGen: UInt64? = nil,
                                                forceReconnect: Bool) async throws {
        func stillValid() -> Bool {
            let ipcOK = expectedIPCGen.map { pendingBroadcastIPCGen == $0 && broadcastServer.isCurrentClient($0) } ?? true
            return phase == .listening && joinedPlatform == .xhh &&
                connectionID == expectedConnID && currentUserID == expectedUserID &&
                shareOpID == expectedOpID && ipcOK
        }

        var needReconnect = forceReconnect
        if !needReconnect && (invisible || !media.isVolcVisible) {
            do {
                try await media.becomeVisibleAsync()
                guard stillValid() else { throw CancellationError() }
                invisible = false
            } catch {
                guard stillValid() else { throw CancellationError() }
                // Fall back to a clean visible RTC reconnect (matching desktop userVisibility=true)
                // whenever in-place visibility switching times out or is refused.
                needReconnect = true
            }
        }

        if needReconnect {
            guard let cred = credentials else {
                throw VoiceError("当前频道凭据缺失，无法切换为可见推流")
            }
            try await media.reconnectVolcVisibly(cred, shouldContinue: stillValid)
            guard stillValid() else { throw CancellationError() }
            invisible = false
            // Apply current user intent (rather than pre-await snapshots) so toggling mute/mic during reconnect is respected.
            if muted {
                try? media.setMuted(true)
            }
            if mic {
                if (try? media.microphone(true)) == nil {
                    mic = false
                }
            }
        }
    }

    private func scheduleHeyboxScreenShareAnnounce(connID: UUID, lifetimeID: UInt64) {
        guard signalingInChannel, let sessionID = credentials?.session_id, !sessionID.isEmpty else { return }
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        shareAnnounceSeq &+= 1
        let seq = shareAnnounceSeq
        let res = Self.heyboxReportedShareResolution
        let fps = Self.heyboxReportedShareFPS
        let prevTask = shareAnnounceTask

        shareAnnounceTask = Task { @MainActor [weak self] in
            await prevTask?.value
            // Skip obsolete quality update before sending, while keeping share lifetime distinct from update sequence.
            guard let self, self.shareLifetimeID == lifetimeID, self.shareAnnounceSeq == seq,
                  self.connectionID == connID, self.localShareMode != .none else { return }
            self.heyboxShareAttempted = true
            do {
                try await Signal.screenShareStart(
                    session: sessionID,
                    cookie: trimmed,
                    resolution: res,
                    frameRate: fps
                )
                if self.shareLifetimeID == lifetimeID && self.connectionID == connID && self.localShareMode != .none {
                    self.heyboxShareSignaled = true
                } else {
                    // Share was stopped or left while /start was in flight; clean up immediately so no ghost share remains.
                    await Signal.screenShareEnd(session: sessionID)
                }
            } catch {
                if self.shareLifetimeID == lifetimeID && self.shareAnnounceSeq == seq &&
                    self.connectionID == connID && self.localShareMode != .none {
                    self.notice = "RTC 共享已推送，但黑盒共享状态上报失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func startHeyboxCameraShare(upgradeSignaling: Bool) async {
        guard phase == .listening, joinedPlatform == .xhh, !shareBusy, let connID = connectionID else { return }
        let accountUID = currentUserID
        shareOpID &+= 1
        let opID = shareOpID
        shareBusy = true
        defer { if self.shareOpID == opID { self.shareBusy = false } }

        // 1. Check / request camera permission
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard phase == .listening, connectionID == connID, currentUserID == accountUID, self.shareOpID == opID else { return }
            guard granted else {
                error = "请在系统设置中允许 VoiceDesk 使用相机"
                return
            }
        } else if auth != .authorized {
            error = "请在系统设置中允许 VoiceDesk 使用相机"
            return
        }

        // 2. Stop any prior local share cleanly (including any armed broadcast)
        broadcastAuthorization = nil
        broadcastServer.stopListening()
        if localShareMode != .none {
            await stopHeyboxLocalShare(stopExtension: true)
            guard phase == .listening, connectionID == connID, currentUserID == accountUID, self.shareOpID == opID else { return }
        }

        do {
            var forceVisibleReconnect = false
            if upgradeSignaling && !signalingInChannel {
                forceVisibleReconnect = try await ensureHeyboxSignalingForShare(
                    expectedConnID: connID,
                    expectedUserID: accountUID,
                    expectedOpID: opID
                )
            }
            guard phase == .listening, connectionID == connID, currentUserID == accountUID, self.shareOpID == opID else { return }
            try await ensureHeyboxVisibleRTCForShare(
                expectedConnID: connID,
                expectedUserID: accountUID,
                expectedOpID: opID,
                forceReconnect: forceVisibleReconnect
            )

            // Start camera capture FIRST to observe the exact first-frame dimensions (landscape vs portrait)
            // before configuring the VolcEngineRTC encoder and publishing — matching Windows desktop flow
            // and eliminating mid-publish portrait->landscape encoder reconfiguration.
            shareConfigLock.lock()
            activeShareGeneration &+= 1
            let camGen = activeShareGeneration
            activeShareSource = .camera
            activeMediaPublishID = 0
            lastReportedShareDimW = 0
            lastReportedShareDimH = 0
            lastReportedShareFPS = 0
            pendingCameraDimW = 0
            pendingCameraDimH = 0
            shareConfigLock.unlock()

            let startResult: Result<Bool, Error> = await withCheckedContinuation { continuation in
                cameraCapturer.start(
                    position: cameraPosition,
                    quality: shareQuality,
                    orientationMode: cameraOrientationMode,
                    mirrorFrontOutput: cameraMirrored,
                    generation: camGen
                ) { res in
                    continuation.resume(returning: res)
                }
            }
            // Only tear down if this operation is still the owner of camGen; never stop a newer share after leave/rejoin.
            guard phase == .listening, connectionID == connID, currentUserID == accountUID, self.shareOpID == opID else {
                shareConfigLock.lock()
                let stillOwnsGen = (activeShareGeneration == camGen && activeShareSource == .camera)
                if stillOwnsGen {
                    activeShareGeneration &+= 1
                    activeShareSource = .none
                    activeMediaPublishID = 0
                }
                shareConfigLock.unlock()
                if stillOwnsGen {
                    cameraCapturer.stop()
                    media.stopHeyboxScreenPublish()
                }
                return
            }
            switch startResult {
            case .success(let hasTorch):
                // Wait up to 1.5s for the first camera frame's exact dimensions before publishing RTC.
                var probedW = 0
                var probedH = 0
                for _ in 0..<30 {
                    shareConfigLock.lock()
                    probedW = pendingCameraDimW
                    probedH = pendingCameraDimH
                    shareConfigLock.unlock()
                    if probedW > 0 && probedH > 0 { break }
                    try? await Task.sleep(for: .milliseconds(50))
                    guard phase == .listening, connectionID == connID, currentUserID == accountUID, self.shareOpID == opID else {
                        cameraCapturer.stop()
                        return
                    }
                }
                let finalW = probedW > 0 ? probedW : (cameraOrientationMode == .portrait ? shareQuality.shortEdge : shareQuality.longEdge)
                let finalH = probedH > 0 ? probedH : (cameraOrientationMode == .portrait ? shareQuality.longEdge : shareQuality.shortEdge)
                let (publishID, _) = try media.startHeyboxScreenPublish(
                    quality: shareQuality,
                    includeAudio: false,
                    initialWidth: finalW,
                    initialHeight: finalH
                )
                shareConfigLock.lock()
                let stillSame = (activeShareGeneration == camGen && activeShareSource == .camera)
                if stillSame {
                    activeMediaPublishID = publishID
                }
                shareConfigLock.unlock()
                guard stillSame else {
                    cameraCapturer.stop()
                    media.stopHeyboxScreenPublish()
                    return
                }

                cameraTorchAvailable = hasTorch
                cameraTorchOn = false
                shareLifetimeID &+= 1
                localShareMode = .camera
                sharePausedReason = nil
                shareResolutionText = "\(finalW)×\(finalH) · \(shareQuality.fps)fps"

                // Wait briefly for the first real camera frame to reach VolcEngineRTC before announcing on Heybox HTTP.
                var gotFirstFrame = false
                for _ in 0..<40 {
                    if media.pushedScreenFrameCount(for: publishID) > 0 {
                        gotFirstFrame = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                    guard phase == .listening, connectionID == connID, currentUserID == accountUID,
                          self.shareOpID == opID, localShareMode == .camera else { return }
                }
                if gotFirstFrame {
                    notice = "已开始黑盒相机共享"
                } else {
                    notice = "相机已启动但尚未产出首帧，请查看下方推流状态"
                }
                scheduleHeyboxScreenShareAnnounce(connID: connID, lifetimeID: shareLifetimeID)
            case .failure(let err):
                shareConfigLock.lock()
                if activeShareGeneration == camGen && activeShareSource == .camera {
                    activeShareGeneration &+= 1
                    activeShareSource = .none
                    activeMediaPublishID = 0
                }
                shareConfigLock.unlock()
                cameraCapturer.stop()
                error = err.localizedDescription
            }
        } catch {
            if !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
    }

    func prepareHeyboxScreenBroadcast(upgradeSignaling: Bool) async {
        guard phase == .listening, joinedPlatform == .xhh, !shareBusy, let connID = connectionID else { return }
        let accountUID = currentUserID
        shareOpID &+= 1
        let opID = shareOpID
        shareBusy = true
        defer { if self.shareOpID == opID { self.shareBusy = false } }

        if localShareMode == .camera {
            await stopHeyboxLocalShare(stopExtension: false)
            guard phase == .listening, connectionID == connID, currentUserID == accountUID, self.shareOpID == opID else { return }
        }

        // Defer becomeVisible() and signaling upgrade until ReplayKit actually connects so cancelling leaves stealth intact.
        switch broadcastServer.startListening(ttlSeconds: 90) {
        case .success:
            broadcastAuthorization = BroadcastAuthorization(
                connectionID: connID,
                expiresAt: Date().addingTimeInterval(90),
                upgradeSignalingOnConnect: upgradeSignaling
            )
            showBroadcastSheet = true
        case .failure(let err):
            error = err.localizedDescription
        }
    }

    func stopHeyboxLocalShare(stopExtension: Bool = true, preservePendingIPCGen: Bool = false) async {
        // Immediately invalidate active source & generation so no in-flight frames can enter RTC.
        shareConfigLock.lock()
        activeShareGeneration &+= 1
        activeShareSource = .none
        activeBroadcastIPCGen = 0
        activeMediaPublishID = 0
        lastReportedShareDimW = 0
        lastReportedShareDimH = 0
        lastReportedShareFPS = 0
        shareConfigLock.unlock()

        if !preservePendingIPCGen {
            pendingBroadcastIPCGen = 0
        }
        broadcastAuthorization = nil
        broadcastServer.stopListening()
        cameraCapturer.stop()
        if stopExtension {
            broadcastServer.stopActiveBroadcast()
        }
        media.stopHeyboxScreenPublish()

        localShareMode = .none
        cameraTorchAvailable = false
        cameraTorchOn = false
        sharePausedReason = nil
        shareResolutionText = nil

        shareLifetimeID &+= 1
        shareAnnounceSeq &+= 1
        let prevTask = shareAnnounceTask
        let needsEnd = heyboxShareSignaled || heyboxShareAttempted
        heyboxShareSignaled = false
        heyboxShareAttempted = false
        let sessionID = credentials?.session_id ?? ""

        let endTask = Task { @MainActor in
            await prevTask?.value
            if needsEnd && !sessionID.isEmpty {
                await Signal.screenShareEnd(session: sessionID)
            }
        }
        shareAnnounceTask = endTask
        await endTask.value
    }

    private func tearDownHeyboxLocalShareOnLeave() {
        shareOpID &+= 1
        shareBusy = false
        shareLifetimeID &+= 1
        shareAnnounceSeq &+= 1
        shareAnnounceTask = nil
        broadcastAuthorization = nil
        pendingBroadcastIPCGen = 0

        shareConfigLock.lock()
        activeShareGeneration &+= 1
        activeShareSource = .none
        activeBroadcastIPCGen = 0
        activeMediaPublishID = 0
        lastReportedShareDimW = 0
        lastReportedShareDimH = 0
        lastReportedShareFPS = 0
        shareConfigLock.unlock()

        cameraCapturer.stop()
        broadcastServer.stopServer()
        media.stopHeyboxScreenPublish()

        localShareMode = .none
        cameraTorchAvailable = false
        cameraTorchOn = false
        sharePausedReason = nil
        shareResolutionText = nil
        showBroadcastSheet = false
        pendingStealthShareKind = nil
        heyboxShareSignaled = false
        heyboxShareAttempted = false
    }

    func switchShareCamera() {
        guard localShareMode == .camera else { return }
        let next: AVCaptureDevice.Position = (cameraPosition == .back) ? .front : .back
        cameraCapturer.switchCamera(to: next) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.localShareMode == .camera else { return }
                switch result {
                case .success(let hasTorch):
                    self.cameraPosition = next
                    self.cameraTorchAvailable = hasTorch
                    self.cameraTorchOn = false
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    func toggleShareMirror() {
        cameraMirrored.toggle()
        cameraCapturer.setMirrorFrontOutput(cameraMirrored)
    }

    func toggleShareTorch() {
        guard localShareMode == .camera, cameraTorchAvailable else { return }
        let want = !cameraTorchOn
        cameraCapturer.setTorch(want) { [weak self] actual in
            Task { @MainActor [weak self] in
                self?.cameraTorchOn = actual
            }
        }
    }

    func setCameraOrientationMode(_ mode: CameraOrientationMode) {
        cameraOrientationMode = mode
        cameraCapturer.setOrientationMode(mode)
    }

    func setShareQuality(_ quality: HeyboxShareQuality) {
        guard shareQuality != quality else { return }
        shareQuality = quality
        shareConfigLock.lock()
        lastReportedShareDimW = 0
        lastReportedShareDimH = 0
        lastReportedShareFPS = 0
        shareConfigLock.unlock()
        if localShareMode == .camera {
            cameraCapturer.updateQuality(quality)
            shareResolutionText = quality.label
        } else if localShareMode == .screen {
            broadcastServer.updateConfig(quality.broadcastConfig(shareAudio: shareAudioEnabled))
            shareResolutionText = quality.label
        }
        // Heybox HTTP signaling always stays fixed at 480p / 15fps; only capture & VolcEngineRTC
        // encoder adopt the user's real selected resolution and FPS.
    }

    func setShareAudioEnabled(_ enabled: Bool) {
        guard shareAudioEnabled != enabled else { return }
        if localShareMode == .screen {
            guard media.updateHeyboxScreenAudioPublish(enabled) else {
                error = "切换共享音频状态失败，请稍后重试"
                return
            }
            shareAudioEnabled = enabled
            broadcastServer.updateConfig(shareQuality.broadcastConfig(shareAudio: enabled))
        } else {
            shareAudioEnabled = enabled
        }
    }
}
