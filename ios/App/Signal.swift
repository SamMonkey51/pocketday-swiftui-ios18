import Foundation

enum VoicePlatform: String, Codable, Sendable, CaseIterable, Identifiable {
    case xhh
    case oopz

    var id: String { rawValue }
    var badgeText: String { self == .oopz ? "Oopz" : "黑盒" }
}

struct VoiceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct VoiceRoom: Decodable, Sendable, Identifiable, Equatable {
    let room_id: String
    let avatar: String?
    let name: String
    let count: Int?
    let members: [VoiceChannel.Member]?
    var platform: VoicePlatform = .xhh
    var areaCode: String? = nil

    var id: String { platform == .oopz ? "oopz:" + room_id : room_id }

    private enum CodingKeys: String, CodingKey {
        case room_id, avatar, name, count, members
    }

    init(room_id: String, avatar: String?, name: String, count: Int?,
         members: [VoiceChannel.Member]?, platform: VoicePlatform = .xhh, areaCode: String? = nil) {
        self.room_id = room_id
        self.avatar = avatar
        self.name = name
        self.count = count
        self.members = members
        self.platform = platform
        self.areaCode = areaCode
    }
}

struct VoiceChannel: Decodable, Sendable, Identifiable, Equatable {
    let channel_id: String
    let name: String
    let count: Int
    let members: [Member]?
    var hasPassword: Bool = false
    var groupID: String? = nil
    var channelType: Int = 0

    struct Member: Decodable, Sendable, Equatable {
        let user_id: String
        let nickname: String
        let avatar: String?
        let sharing: Bool
        var commonID: String? = nil
        var micMuted: Bool = false
        var speakerMuted: Bool = false
        var stealth: Bool = false
        var displayName: String { nickname.isEmpty ? user_id : nickname }

        private enum CodingKeys: String, CodingKey {
            case user_id, nickname, avatar, sharing
        }

        init(user_id: String, nickname: String, avatar: String?, sharing: Bool,
             commonID: String? = nil, micMuted: Bool = false, speakerMuted: Bool = false, stealth: Bool = false) {
            self.user_id = user_id
            self.nickname = nickname
            self.avatar = avatar
            self.sharing = sharing
            self.commonID = commonID
            self.micMuted = micMuted
            self.speakerMuted = speakerMuted
            self.stealth = stealth
        }
    }

    var id: String { channel_id }

    private enum CodingKeys: String, CodingKey {
        case channel_id, name, count, members, channel_type, group_id
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channel_id = try c.decode(String.self, forKey: .channel_id)
        name = try c.decode(String.self, forKey: .name)
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
        members = try c.decodeIfPresent([Member].self, forKey: .members)
        channelType = try c.decodeIfPresent(Int.self, forKey: .channel_type) ?? 0
        groupID = try c.decodeIfPresent(String.self, forKey: .group_id)
        hasPassword = false
    }

    init(channel_id: String, name: String, count: Int, members: [Member]?, hasPassword: Bool = false, groupID: String? = nil, channelType: Int = 0) {
        self.channel_id = channel_id
        self.name = name
        self.count = count
        self.members = members
        self.hasPassword = hasPassword
        self.groupID = groupID
        self.channelType = channelType
    }
}

struct Credentials: Decodable, Sendable {
    var session_id: String
    let channel_id: String
    let user_id: String
    let app_id: String
    let token: String
    var provider: String? = nil
    var pid: String? = nil
    var join_user_id: String? = nil
    var platform: VoicePlatform = .xhh
    var channelExited: Bool = false
    var source: String? = nil
    var expireAt: Date? = nil

    var rtcProvider: RTCProvider {
        RTCProvider(rawValue: (provider ?? "volc").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .volc
    }

    private enum CodingKeys: String, CodingKey {
        case session_id, channel_id, user_id, app_id, token
    }

    init(session_id: String, channel_id: String, user_id: String, app_id: String, token: String,
         provider: String? = nil, pid: String? = nil, join_user_id: String? = nil, platform: VoicePlatform = .xhh,
         channelExited: Bool = false, source: String? = nil, expireAt: Date? = nil) {
        self.session_id = session_id
        self.channel_id = channel_id
        self.user_id = user_id
        self.app_id = app_id
        self.token = token
        self.provider = provider
        self.pid = pid
        self.join_user_id = join_user_id
        self.platform = platform
        self.channelExited = channelExited
        self.source = source
        self.expireAt = expireAt
    }
}

struct SMSSendResult: Decodable, Sendable {
    let sent: Bool?
    let remain_time: Int?
    let msg: String?
    let captcha_required: Bool?
    let challenge_mode: String?
    let appid: String?
}

struct AccountLoginResult: Decodable, Sendable {
    let logged_in: Bool?
    let cookie: String?
    let user_id: String?
    let nickname: String?
    let avatar: String?
    let captcha_required: Bool?
    let challenge_mode: String?
    let appid: String?
}

struct DeviceTokenResult: Decodable, Sendable {
    let x_xhh_tokenid: String
}

struct CookieRenewResult: Decodable, Sendable {
    let cookie: String
    let user_id: String
    let nickname: String?
    let avatar: String?
}

struct OopzSignatureRotation: Decodable, Sendable {
    let uid: String
    let old_signature: String
    let new_signature: String
}

struct QRLoginInfo: Decodable, Sendable {
    let qr: String
    let url: String
    let expire: Int
}

struct QRPollResult: Decodable, Sendable {
    let state: String
    let error_msg: String?
    let cookie: String?
    let user_id: String?
    let nickname: String?
    let avatar: String?
}

struct AccountProfile: Codable, Sendable, Equatable {
    let user_id: String
    let nickname: String
    let avatar: String?

    var displayName: String {
        nickname.isEmpty ? "小黑盒用户" : nickname
    }
}

// MARK: - OOPZ Models

struct OopzAuthRecord: Codable, Sendable, Equatable {
    let uid: String
    var signature: String
    var nickname: String
    var avatar: String?
    var common_id: String?
    var stealth: Bool
    var device_id: String
    var signature_near_expired: Int64?
    var saved_at: Int64?

    init(uid: String,
         signature: String,
         nickname: String,
         avatar: String?,
         common_id: String?,
         stealth: Bool,
         device_id: String,
         signature_near_expired: Int64? = nil,
         saved_at: Int64? = nil) {
        self.uid = uid
        self.signature = signature
        self.nickname = nickname
        self.avatar = avatar
        self.common_id = common_id
        self.stealth = stealth
        self.device_id = device_id
        self.signature_near_expired = signature_near_expired
        self.saved_at = saved_at
    }

    var displayName: String {
        nickname.isEmpty ? "Oopz 用户" : nickname
    }

    var displayID: String {
        if let cid = common_id, !cid.isEmpty { return cid }
        return uid
    }
}

struct OopzLoginResult: Decodable, Sendable {
    let logged_in: Bool
    let uid: String
    let signature: String
    let signature_near_expired: Int64?
    let nickname: String?
    let avatar: String?
    let common_id: String?
    let stealth: Bool?
    let device_id: String?
}

struct OopzQRCreateResult: Decodable, Sendable {
    let code: String
    let qr_content: String
    let expire_at: Int64
}

struct OopzQRStatusResult: Decodable, Sendable {
    let status: String
    let confirmed: Bool
    let expired: Bool
    let cancelled: Bool
    let uid: String?
    let signature: String?
    let signature_near_expired: Int64?
    let nickname: String?
    let avatar: String?
    let common_id: String?
    let stealth: Bool?
    let message: String?
}

struct OopzPersonProfile: Decodable, Sendable {
    let uid: String
    let common_id: String?
    let nickname: String?
    let avatar: String?
}

struct OopzArea: Decodable, Sendable {
    let area_id: String
    let code: String?
    let name: String
    let avatar: String?
    let banner: String?
    let owner: String?
    let group_id: String?
    let group_name: String?

    func toVoiceRoom() -> VoiceRoom {
        VoiceRoom(
            room_id: area_id,
            avatar: (avatar?.isEmpty == false) ? avatar : banner,
            name: name.isEmpty ? "Oopz 域 \(area_id)" : name,
            count: nil,
            members: nil,
            platform: .oopz,
            areaCode: code
        )
    }
}

struct ChannelGroup: Decodable, Sendable, Identifiable, Equatable {
    let group_id: String
    let name: String
    let sort: Int64?
    var id: String { group_id }
}

typealias OopzChannelGroup = ChannelGroup

struct HeyboxRoomSnapshot: Decodable, Sendable {
    let room_id: String
    let groups: [ChannelGroup]?
    let voice_channels: [VoiceChannel]?
    let text_channels: [VoiceChannel]?
}

struct ChatImage: Decodable, Sendable, Equatable, Identifiable {
    let url: String
    let width: Int64?
    let height: Int64?
    var id: String { url }
}

typealias OopzChatImage = ChatImage

struct ChatMessage: Decodable, Sendable, Identifiable, Equatable {
    let msg_id: String
    let im_seq: String?
    let room_id: String
    let channel_id: String
    let channel_type: Int?
    let msg_type: Int?
    let user_id: String
    let nickname: String?
    let avatar: String?
    let msg: String
    let send_time_ms: Int64
    let is_revoke: Bool
    let is_sticker: Bool?
    let reply_id: String?
    let reply_nickname: String?
    let reply_msg: String?
    let imgs: [ChatImage]?
    let emojis: [String: String]?
    let file_url: String?
    let file_name: String?
    let file_size: Int64?
    let file_size_text: String?

    var id: String {
        if !msg_id.isEmpty { return msg_id }
        if let seq = im_seq, !seq.isEmpty { return seq }
        return "\(send_time_ms)-\(user_id)-\(msg.hashValue)"
    }

    var paginationCursor: String {
        if let seq = im_seq, !seq.isEmpty { return seq }
        return msg_id
    }

    var replyCursor: String {
        if let seq = im_seq, !seq.isEmpty { return seq }
        return msg_id
    }

    var displayName: String {
        if let n = nickname, !n.isEmpty { return n }
        return user_id.isEmpty ? "成员" : user_id
    }

    var formattedFileSize: String? {
        if let text = file_size_text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        guard let sz = file_size, sz > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: sz, countStyle: .file)
    }
}

struct HeyboxChatMessagesResult: Decodable, Sendable {
    let room_id: String
    let channel_id: String
    let messages: [ChatMessage]?
}

struct HeyboxChatSendResult: Decodable, Sendable {
    let msg_id: String
    let im_seq: String?
    let heychat_ack_id: String?
}

struct OopzAreaSnapshot: Decodable, Sendable {
    let area_id: String
    let area_name: String?
    let groups: [ChannelGroup]?
    let voice_channels: [OopzChannel]?
    let text_channels: [OopzChannel]?
}

struct OopzAreaMember: Decodable, Sendable, Identifiable, Equatable {
    let user_id: String
    let common_id: String?
    let nickname: String
    let avatar: String?
    let online: Bool
    let activity_kind: String?
    let activity_label: String?

    var id: String { user_id }
    var displayName: String { nickname.isEmpty ? user_id : nickname }
}

struct OopzAreaMembersResult: Decodable, Sendable {
    let area_id: String
    let total_count: Int64?
    let raw_count: Int64?
    let members: [OopzAreaMember]?
}

struct OopzChatMessage: Decodable, Sendable, Identifiable, Equatable {
    let msg_id: String
    let area_id: String
    let channel_id: String
    let user_id: String
    let nickname: String?
    let avatar: String?
    let msg: String
    let send_time_ms: Int64
    let is_revoke: Bool
    let is_sticker: Bool?
    let reply_id: String?
    let reply_nickname: String?
    let reply_msg: String?
    let imgs: [ChatImage]?
    let file_url: String?
    let file_name: String?
    let file_size: Int64?

    var id: String { msg_id }
    var displayName: String {
        if let n = nickname, !n.isEmpty { return n }
        return user_id
    }

    func toChatMessage() -> ChatMessage {
        ChatMessage(
            msg_id: msg_id,
            im_seq: msg_id,
            room_id: area_id,
            channel_id: channel_id,
            channel_type: 1,
            msg_type: (is_sticker == true) ? 7 : nil,
            user_id: user_id,
            nickname: nickname,
            avatar: avatar,
            msg: msg,
            send_time_ms: send_time_ms,
            is_revoke: is_revoke,
            is_sticker: is_sticker,
            reply_id: reply_id,
            reply_nickname: reply_nickname,
            reply_msg: reply_msg,
            imgs: imgs,
            emojis: nil,
            file_url: file_url,
            file_name: file_name,
            file_size: file_size,
            file_size_text: nil
        )
    }
}

struct OopzChatMessagesResult: Decodable, Sendable {
    let area_id: String
    let channel_id: String
    let messages: [OopzChatMessage]?
}

struct OopzSendChatResult: Decodable, Sendable {
    let msg_id: String
    let timestamp_ms: Int64
}

struct OopzChannelMember: Decodable, Sendable {
    let user_id: String
    let common_id: String?
    let nickname: String
    let avatar: String?
    let mic_muted: Bool
    let speaker_muted: Bool
    let screen_sharing: Bool
    let stealth: Bool

    func toMember() -> VoiceChannel.Member {
        VoiceChannel.Member(
            user_id: user_id,
            nickname: nickname,
            avatar: avatar,
            sharing: screen_sharing,
            commonID: common_id,
            micMuted: mic_muted,
            speakerMuted: speaker_muted,
            stealth: stealth
        )
    }
}

struct OopzChannel: Decodable, Sendable {
    let channel_id: String
    let name: String
    let type: String
    let group_id: String?
    let has_password: Bool
    let count: Int
    let members: [OopzChannelMember]?

    func toVoiceChannel() -> VoiceChannel {
        let converted = (members ?? []).map { $0.toMember() }
        return VoiceChannel(
            channel_id: channel_id,
            name: name,
            count: max(count, converted.count),
            members: converted,
            hasPassword: has_password,
            groupID: group_id
        )
    }
}

struct OopzEnterVoiceResult: Decodable, Sendable {
    let area_id: String
    let channel_id: String
    let room_id: String
    let provider: String
    let supplier: String
    let app_id: String
    let token: String
    let user_id: String
    let join_user_id: String?
    let pid: String
    let expire_seconds: Int64
    let expire_at: Int64
    let channel_exited: Bool
}

struct OopzScreenShareSignResult: Decodable, Sendable {
    let sign: String
    let sign_pid: String
    let sign_bound_uid: String?
    let sign_pid_bound_uid: String?
    let room_id: String
}

enum OopzWatchHelper {
    static func isLikelyAgoraToken(_ value: String) -> Bool {
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 32 else { return false }
        if s.hasPrefix("007") || s.hasPrefix("006") { return true }
        return !s.allSatisfy(\.isNumber)
    }

    private static func parseCanonicalUint32(_ raw: String) -> UInt? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.first != "0", trimmed.allSatisfy(\.isNumber),
              let u32 = UInt32(trimmed), u32 > 0 else { return nil }
        return UInt(u32)
    }

    static func resolveAgoraExCredentials(sign: String, signPid: String, fallbackPid: String,
                                          avoidUid1: UInt = 0, avoidUid2: UInt = 0,
                                          signBoundUID: String = "", signPidBoundUID: String = "",
                                          sameChannelAsMain: Bool = true) -> (token: String, localUid: UInt) {
        let trimmedSign = sign.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSignPid = signPid.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFallback = fallbackPid.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackNumeric = UInt32(trimmedFallback).map(UInt.init) ?? 0

        func collides(_ candidate: UInt) -> Bool {
            candidate == 0 ||
                (avoidUid1 != 0 && candidate == avoidUid1) ||
                (avoidUid2 != 0 && candidate == avoidUid2) ||
                (sameChannelAsMain && fallbackNumeric != 0 && candidate == fallbackNumeric)
        }

        func pickNonCollidingUID() -> UInt {
            for _ in 0..<32 {
                let candidate = UInt.random(in: 100_000_000...UInt(Int32.max))
                if !collides(candidate) {
                    return candidate
                }
            }
            var fallback: UInt = 100_000_001
            while collides(fallback) { fallback += 1 }
            return fallback
        }

        let signPidIsToken = isLikelyAgoraToken(trimmedSignPid)
        if signPidIsToken {
            // Honor bound numeric UID in sign_pid 007 AccessToken2 verbatim (matching desktop OopzModels.cs);
            // only allocate a random UID for wildcard/unbound tokens.
            let bound = signPidBoundUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !bound.isEmpty {
                if let boundNum = parseCanonicalUint32(bound), !collides(boundNum) {
                    return (trimmedSignPid, boundNum)
                }
            } else {
                return (trimmedSignPid, pickNonCollidingUID())
            }
        }

        guard !trimmedSign.isEmpty else { return ("", 0) }

        let boundSign = signBoundUID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !boundSign.isEmpty {
            if let boundNum = parseCanonicalUint32(boundSign), !collides(boundNum) {
                return (trimmedSign, boundNum)
            }
            return ("", 0)
        }

        let legacySignPid = signPidIsToken ? "" : trimmedSignPid
        let localUID: UInt = {
            if let parsed = UInt32(legacySignPid), parsed > 0 { return UInt(parsed) }
            if fallbackNumeric > 0 { return fallbackNumeric }
            // FNV-1a deterministic non-zero numeric UID
            let seed = legacySignPid.isEmpty ? trimmedFallback : legacySignPid
            var hash: UInt32 = 2166136261
            for b in seed.utf8 {
                hash ^= UInt32(b)
                hash = hash &* 16777619
            }
            let clamped = UInt(hash & 0x7FFF_FFFF)
            return clamped == 0 ? 1 : clamped
        }()
        if collides(localUID) {
            return (trimmedSign, pickNonCollidingUID())
        }
        return (trimmedSign, localUID)
    }
}

enum Signal {
    private struct Request: Encodable, Sendable {
        let action: String
        var cookie: String? = nil
        var room: String? = nil
        var rooms: [String]? = nil
        var channel: String? = nil
        var channel_type: Int64? = nil
        var session: String? = nil
        var rtc_only: Bool? = nil
        var require_empty: Bool? = nil
        var phone_code: String? = nil
        var phone_num: String? = nil
        var code: String? = nil
        var password: String? = nil
        var ticket: String? = nil
        var randstr: String? = nil
        var x_xhh_tokenid: String? = nil
        var sm_device_id: String? = nil
        var qr: String? = nil
        var uid: String? = nil
        var signature: String? = nil
        var token: String? = nil
        var device_id: String? = nil
        var stealth: Bool? = nil
        var is_invite: Bool? = nil
        var anchor: String? = nil
        var opt_type: String? = nil
        var uids: [String]? = nil
        var before_id: String? = nil
        var size: Int64? = nil
        var offset_start: Int64? = nil
        var offset_end: Int64? = nil
        var content: String? = nil
        var message_id: String? = nil
        var reference_id: String? = nil
        var timestamp_ms: Int64? = nil
        var resolution: Int64? = nil
        var frame_rate: Int64? = nil
    }

    @MainActor static var onOopzSignatureRotated: (@MainActor (OopzSignatureRotation) -> Void)?

    private struct Reply<T: Decodable>: Decodable {
        let data: T?
        let error: String?
        let oopz_rotated_signature: OopzSignatureRotation?
    }

    private static func call<T: Decodable & Sendable>(_ input: Request, as type: T.Type, priority: TaskPriority = .userInitiated) async throws -> T? {
        try await Task.detached(priority: priority) {
            let data = try JSONEncoder().encode(input)
            let json = String(decoding: data, as: UTF8.self)
            guard let pointer = json.withCString({ VDVoiceCall($0) }) else {
                throw VoiceError("信令服务未返回数据")
            }
            defer { VDVoiceFree(pointer) }
            let response = Data(bytes: pointer, count: strlen(pointer))
            let reply = try JSONDecoder().decode(Reply<T>.self, from: response)
            if let error = reply.error { throw VoiceError(error) }
            if let rotated = reply.oopz_rotated_signature {
                Task { @MainActor in
                    Self.onOopzSignatureRotated?(rotated)
                }
            }
            return reply.data
        }.value
    }

    // MARK: - Heybox

    static func rooms(cookie: String, priority: TaskPriority = .userInitiated) async throws -> [VoiceRoom] {
        try await call(Request(action: "rooms", cookie: cookie), as: [VoiceRoom].self, priority: priority) ?? []
    }

    static func channels(in room: String, cookie: String, priority: TaskPriority = .userInitiated) async throws -> [VoiceChannel] {
        try await call(Request(action: "channels", cookie: cookie, room: room), as: [VoiceChannel].self, priority: priority) ?? []
    }

    static func heyboxRoomSnapshot(in room: String, cookie: String, priority: TaskPriority = .userInitiated) async throws -> HeyboxRoomSnapshot {
        guard let value = try await call(
            Request(action: "heybox_room_snapshot", cookie: cookie, room: room),
            as: HeyboxRoomSnapshot.self,
            priority: priority
        ) else { throw VoiceError("读取黑盒房间频道无响应") }
        return value
    }

    static func heyboxChatMessages(room: String, channel: String, cookie: String, beforeSeq: String = "",
                                   limit: Int64 = 40, priority: TaskPriority = .userInitiated) async throws -> HeyboxChatMessagesResult {
        guard let value = try await call(
            Request(action: "heybox_chat_messages", cookie: cookie, room: room, channel: channel,
                    before_id: beforeSeq.isEmpty ? nil : beforeSeq, size: limit),
            as: HeyboxChatMessagesResult.self,
            priority: priority
        ) else { throw VoiceError("读取黑盒频道消息无响应") }
        return value
    }

    static func heyboxChatSend(room: String, channel: String, channelType: Int, cookie: String,
                               content: String, replyID: String = "") async throws -> HeyboxChatSendResult {
        guard let value = try await call(
            Request(action: "heybox_chat_send", cookie: cookie, room: room, channel: channel,
                    channel_type: Int64(channelType > 0 ? channelType : 1),
                    content: content, reference_id: replyID.isEmpty ? nil : replyID),
            as: HeyboxChatSendResult.self
        ) else { throw VoiceError("发送黑盒消息无响应") }
        return value
    }

    static func heyboxChatRevoke(room: String, channel: String, cookie: String, messageID: String) async throws {
        _ = try await call(
            Request(action: "heybox_chat_revoke", cookie: cookie, room: room, channel: channel, message_id: messageID),
            as: Bool.self
        )
    }

    static func profile(cookie: String, rooms: [String]) async throws -> AccountProfile? {
        try await call(Request(action: "profile", cookie: cookie, rooms: rooms), as: AccountProfile.self)
    }

    static func exchangeDeviceToken(smDeviceID: String) async throws -> DeviceTokenResult {
        guard let value = try await call(
            Request(action: "login_device_token", sm_device_id: smDeviceID),
            as: DeviceTokenResult.self
        ) else { throw VoiceError("交换设备安全标识无响应") }
        return value
    }

    static func sendSMS(phoneCode: String, phoneNum: String, ticket: String = "", randstr: String = "",
                        xhhTokenID: String = "", smDeviceID: String = "", cookieHint: String = "") async throws -> SMSSendResult {
        guard let value = try await call(
            Request(action: "login_sms_send",
                    cookie: cookieHint.isEmpty ? nil : cookieHint,
                    phone_code: phoneCode, phone_num: phoneNum,
                    ticket: ticket.isEmpty ? nil : ticket,
                    randstr: randstr.isEmpty ? nil : randstr,
                    x_xhh_tokenid: xhhTokenID.isEmpty ? nil : xhhTokenID,
                    sm_device_id: smDeviceID.isEmpty ? nil : smDeviceID),
            as: SMSSendResult.self
        ) else { throw VoiceError("发送验证码无响应") }
        return value
    }

    static func loginSMS(phoneCode: String, phoneNum: String, code: String, ticket: String = "", randstr: String = "",
                         xhhTokenID: String = "", smDeviceID: String = "", cookieHint: String = "") async throws -> AccountLoginResult {
        guard let value = try await call(
            Request(action: "login_sms",
                    cookie: cookieHint.isEmpty ? nil : cookieHint,
                    phone_code: phoneCode, phone_num: phoneNum, code: code,
                    ticket: ticket.isEmpty ? nil : ticket,
                    randstr: randstr.isEmpty ? nil : randstr,
                    x_xhh_tokenid: xhhTokenID.isEmpty ? nil : xhhTokenID,
                    sm_device_id: smDeviceID.isEmpty ? nil : smDeviceID),
            as: AccountLoginResult.self
        ) else { throw VoiceError("短信登录无响应") }
        return value
    }

    static func loginPassword(phoneCode: String, phoneNum: String, password: String, ticket: String = "", randstr: String = "",
                              xhhTokenID: String = "", smDeviceID: String = "", cookieHint: String = "") async throws -> AccountLoginResult {
        guard let value = try await call(
            Request(action: "login_password",
                    cookie: cookieHint.isEmpty ? nil : cookieHint,
                    phone_code: phoneCode, phone_num: phoneNum, password: password,
                    ticket: ticket.isEmpty ? nil : ticket,
                    randstr: randstr.isEmpty ? nil : randstr,
                    x_xhh_tokenid: xhhTokenID.isEmpty ? nil : xhhTokenID,
                    sm_device_id: smDeviceID.isEmpty ? nil : smDeviceID),
            as: AccountLoginResult.self
        ) else { throw VoiceError("密码登录无响应") }
        return value
    }

    static func fetchLoginQR(xhhTokenID: String = "", cookieHint: String = "") async throws -> QRLoginInfo {
        guard let value = try await call(
            Request(action: "login_qr",
                    cookie: cookieHint.isEmpty ? nil : cookieHint,
                    x_xhh_tokenid: xhhTokenID.isEmpty ? nil : xhhTokenID),
            as: QRLoginInfo.self
        ) else {
            throw VoiceError("未获取到登录二维码")
        }
        return value
    }

    static func pollLoginQR(_ qr: String, xhhTokenID: String = "", cookieHint: String = "") async throws -> QRPollResult {
        guard let value = try await call(
            Request(action: "login_qr_poll",
                    cookie: cookieHint.isEmpty ? nil : cookieHint,
                    x_xhh_tokenid: xhhTokenID.isEmpty ? nil : xhhTokenID,
                    qr: qr),
            as: QRPollResult.self
        ) else {
            throw VoiceError("查询扫码状态无响应")
        }
        return value
    }

    static func renewHeyboxCookie(cookie: String) async throws -> CookieRenewResult {
        guard let value = try await call(
            Request(action: "login_renew", cookie: cookie),
            as: CookieRenewResult.self,
            priority: .utility
        ) else {
            throw VoiceError("续期小黑盒凭据无响应")
        }
        return value
    }

    static func join(room: String, channel: String, cookie: String, rtcOnly: Bool = false) async throws -> Credentials {
        guard let value = try await call(
            Request(action: "join", cookie: cookie, room: room, channel: channel, rtc_only: rtcOnly),
            as: Credentials.self
        ) else { throw VoiceError("频道未返回语音凭据") }
        return value
    }

    static func acquire(room: String, channel: String, cookie: String, requireEmpty: Bool = true) async throws -> Credentials {
        guard let value = try await call(
            Request(action: "acquire", cookie: cookie, room: room, channel: channel, require_empty: requireEmpty),
            as: Credentials.self
        ) else { throw VoiceError("频道未返回语音凭据") }
        return value
    }

    static func rosterChanged(_ session: String) async -> Bool {
        guard !session.isEmpty else { return false }
        return (try? await call(Request(action: "changed", session: session), as: Bool.self, priority: .utility)) == true
    }

    static func active(_ session: String) async -> Bool {
        guard !session.isEmpty else { return false }
        return (try? await call(Request(action: "status", session: session), as: Bool.self, priority: .utility)) == true
    }

    static func leave(_ session: String) async {
        guard !session.isEmpty else { return }
        _ = try? await call(Request(action: "leave", session: session), as: Bool.self)
    }

    static func screenShareStart(session: String, cookie: String, resolution: Int, frameRate: Int) async throws {
        guard !session.isEmpty else { throw VoiceError("请先在共享频道保留房间信令") }
        _ = try await call(
            Request(action: "screen_share_start", cookie: cookie, session: session,
                    resolution: Int64(resolution), frame_rate: Int64(frameRate)),
            as: Bool.self
        )
    }

    static func screenShareEnd(session: String) async {
        guard !session.isEmpty else { return }
        _ = try? await call(Request(action: "screen_share_end", session: session), as: Bool.self)
    }

    // MARK: - OOPZ

    static func oopzSendSMS(phoneCode: String, phoneNum: String, ticket: String = "", randstr: String = "", deviceID: String) async throws -> SMSSendResult {
        guard let value = try await call(
            Request(action: "oopz_sms_send", phone_code: phoneCode, phone_num: phoneNum,
                    ticket: ticket.isEmpty ? nil : ticket, randstr: randstr.isEmpty ? nil : randstr, device_id: deviceID),
            as: SMSSendResult.self
        ) else { throw VoiceError("发送 Oopz 验证码无响应") }
        return value
    }

    static func oopzLoginSMS(phoneCode: String, phoneNum: String, code: String, deviceID: String) async throws -> OopzLoginResult {
        guard let value = try await call(
            Request(action: "oopz_sms_login", phone_code: phoneCode, phone_num: phoneNum, code: code, device_id: deviceID),
            as: OopzLoginResult.self
        ) else { throw VoiceError("Oopz 短信登录无响应") }
        return value
    }

    static func oopzLoginPassword(phoneCode: String, phoneNum: String, password: String, deviceID: String) async throws -> OopzLoginResult {
        guard let value = try await call(
            Request(action: "oopz_password_login", phone_code: phoneCode, phone_num: phoneNum, password: password, device_id: deviceID),
            as: OopzLoginResult.self
        ) else { throw VoiceError("Oopz 密码登录无响应") }
        return value
    }

    static func oopzAutoLogin(auth: OopzAuthRecord) async throws -> OopzLoginResult {
        guard let value = try await call(
            Request(action: "oopz_auto_login", uid: auth.uid, signature: auth.signature, device_id: auth.device_id),
            as: OopzLoginResult.self,
            priority: .utility
        ) else { throw VoiceError("续期 Oopz 凭据无响应") }
        return value
    }

    static func oopzCreateQR(deviceID: String) async throws -> OopzQRCreateResult {
        guard let value = try await call(
            Request(action: "oopz_qr_create", device_id: deviceID),
            as: OopzQRCreateResult.self
        ) else { throw VoiceError("获取 Oopz 二维码无响应") }
        return value
    }

    static func oopzPollQR(code: String, deviceID: String) async throws -> OopzQRStatusResult {
        guard let value = try await call(
            Request(action: "oopz_qr_poll", qr: code, device_id: deviceID),
            as: OopzQRStatusResult.self
        ) else { throw VoiceError("查询 Oopz 扫码状态无响应") }
        return value
    }

    static func oopzCancelQR(code: String, deviceID: String) async {
        _ = try? await call(Request(action: "oopz_qr_cancel", qr: code, device_id: deviceID), as: Bool.self)
    }

    static func oopzSetStealth(auth: OopzAuthRecord, stealth: Bool) async throws {
        _ = try await call(
            Request(action: "oopz_stealth", uid: auth.uid, signature: auth.signature, device_id: auth.device_id, stealth: stealth),
            as: Bool.self
        )
    }

    static func oopzPersonInfos(auth: OopzAuthRecord, uids: [String]) async throws -> [String: OopzPersonProfile] {
        try await call(
            Request(action: "oopz_person_infos", uid: auth.uid, signature: auth.signature, device_id: auth.device_id, uids: uids),
            as: [String: OopzPersonProfile].self
        ) ?? [:]
    }

    static func oopzAreas(auth: OopzAuthRecord, priority: TaskPriority = .userInitiated) async throws -> [OopzArea] {
        try await call(
            Request(action: "oopz_areas", uid: auth.uid, signature: auth.signature, device_id: auth.device_id),
            as: [OopzArea].self, priority: priority
        ) ?? []
    }

    static func oopzFindArea(auth: OopzAuthRecord, code: String, isInvite: Bool) async throws -> OopzArea {
        guard let value = try await call(
            Request(action: "oopz_area_find", code: code, uid: auth.uid, signature: auth.signature,
                    device_id: auth.device_id, is_invite: isInvite),
            as: OopzArea.self
        ) else { throw VoiceError("未找到对应的 Oopz 域") }
        return value
    }

    static func oopzChannels(auth: OopzAuthRecord, areaID: String, priority: TaskPriority = .userInitiated) async throws -> [OopzChannel] {
        try await call(
            Request(action: "oopz_channels", room: areaID, uid: auth.uid, signature: auth.signature, device_id: auth.device_id),
            as: [OopzChannel].self, priority: priority
        ) ?? []
    }

    static func oopzAreaSnapshot(auth: OopzAuthRecord, areaID: String, priority: TaskPriority = .userInitiated) async throws -> OopzAreaSnapshot {
        guard let value = try await call(
            Request(action: "oopz_area_snapshot", room: areaID, uid: auth.uid, signature: auth.signature, device_id: auth.device_id),
            as: OopzAreaSnapshot.self, priority: priority
        ) else { throw VoiceError("读取 Oopz 域频道无响应") }
        return value
    }

    static func oopzAreaMembers(auth: OopzAuthRecord, areaID: String, offsetStart: Int64 = 0, offsetEnd: Int64 = 99,
                                priority: TaskPriority = .utility) async throws -> OopzAreaMembersResult {
        guard let value = try await call(
            Request(action: "oopz_members", room: areaID, uid: auth.uid, signature: auth.signature,
                    device_id: auth.device_id, offset_start: offsetStart, offset_end: offsetEnd),
            as: OopzAreaMembersResult.self, priority: priority
        ) else { throw VoiceError("读取 Oopz 成员列表无响应") }
        return value
    }

    static func oopzChatMessages(auth: OopzAuthRecord, areaID: String, channelID: String, beforeID: String = "",
                                 size: Int64 = 40, priority: TaskPriority = .userInitiated) async throws -> OopzChatMessagesResult {
        guard let value = try await call(
            Request(action: "oopz_chat_messages", room: areaID, channel: channelID, uid: auth.uid,
                    signature: auth.signature, device_id: auth.device_id,
                    before_id: beforeID.isEmpty ? nil : beforeID, size: size),
            as: OopzChatMessagesResult.self, priority: priority
        ) else { throw VoiceError("读取 Oopz 频道消息无响应") }
        return value
    }

    static func oopzChatSend(auth: OopzAuthRecord, areaID: String, channelID: String, content: String,
                             replyID: String = "") async throws -> OopzSendChatResult {
        guard let value = try await call(
            Request(action: "oopz_chat_send", room: areaID, channel: channelID, uid: auth.uid,
                    signature: auth.signature, device_id: auth.device_id, content: content,
                    reference_id: replyID.isEmpty ? nil : replyID),
            as: OopzSendChatResult.self
        ) else { throw VoiceError("发送 Oopz 消息无响应") }
        return value
    }

    static func oopzChatRecall(auth: OopzAuthRecord, areaID: String, channelID: String, messageID: String,
                               timestampMS: Int64) async throws {
        _ = try await call(
            Request(action: "oopz_chat_recall", room: areaID, channel: channelID, uid: auth.uid,
                    signature: auth.signature, device_id: auth.device_id, message_id: messageID,
                    timestamp_ms: timestampMS),
            as: Bool.self
        )
    }

    static func oopzEnter(auth: OopzAuthRecord, areaID: String, channelID: String, password: String = "", rtcOnly: Bool = true) async throws -> OopzEnterVoiceResult {
        guard let value = try await call(
            Request(action: "oopz_enter", room: areaID, channel: channelID, rtc_only: rtcOnly,
                    password: password.isEmpty ? nil : password, uid: auth.uid, signature: auth.signature, device_id: auth.device_id),
            as: OopzEnterVoiceResult.self
        ) else { throw VoiceError("Oopz 进入语音频道无响应") }
        return value
    }

    static func oopzQuit(auth: OopzAuthRecord, areaID: String, channelID: String) async {
        _ = try? await call(
            Request(action: "oopz_quit", room: areaID, channel: channelID, uid: auth.uid, signature: auth.signature, device_id: auth.device_id),
            as: Bool.self
        )
    }

    static func oopzScreenSign(auth: OopzAuthRecord, optType: String = "RECEIVE", channelID: String, anchor: String = "") async throws -> OopzScreenShareSignResult {
        guard let value = try await call(
            Request(action: "oopz_screen_sign", channel: channelID, uid: auth.uid, signature: auth.signature,
                    device_id: auth.device_id, anchor: anchor.isEmpty ? nil : anchor, opt_type: optType),
            as: OopzScreenShareSignResult.self
        ) else { throw VoiceError("获取 Oopz 屏幕共享凭据无响应") }
        return value
    }

    static func oopzTokenUID(token: String) async -> String {
        guard token.hasPrefix("007") else { return "" }
        let dict = try? await call(Request(action: "oopz_token_uid", token: token), as: [String: String].self)
        return dict?["uid"] ?? ""
    }
}
