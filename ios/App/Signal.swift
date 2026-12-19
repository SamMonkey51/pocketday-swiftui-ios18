import Foundation

struct VoiceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct VoiceRoom: Decodable, Sendable, Identifiable {
    let room_id: String
    let avatar: String?
    let name: String
    let count: Int?
    let members: [VoiceChannel.Member]?
    var id: String { room_id }
}

struct VoiceChannel: Decodable, Sendable, Identifiable {
    let channel_id: String
    let name: String
    let count: Int
    let members: [Member]?
    struct Member: Decodable, Sendable {
        let user_id: String
        let nickname: String
        let avatar: String?
        let sharing: Bool
        var displayName: String { nickname.isEmpty ? user_id : nickname }
    }
    var id: String { channel_id }
}

struct Credentials: Decodable, Sendable {
    var session_id: String
    let channel_id: String
    let user_id: String
    let app_id: String
    let token: String
    var source: String? = nil
    var expireAt: Date? = nil

    private enum CodingKeys: String, CodingKey {
        case session_id, channel_id, user_id, app_id, token
    }

    init(session_id: String, channel_id: String, user_id: String, app_id: String, token: String,
         source: String? = nil, expireAt: Date? = nil) {
        self.session_id = session_id
        self.channel_id = channel_id
        self.user_id = user_id
        self.app_id = app_id
        self.token = token
        self.source = source
        self.expireAt = expireAt
    }
}

struct SMSSendResult: Decodable, Sendable {
    let sent: Bool?
    let remain_time: Int?
    let msg: String?
    let captcha_required: Bool?
    let appid: String?
}

struct AccountLoginResult: Decodable, Sendable {
    let logged_in: Bool?
    let cookie: String?
    let user_id: String?
    let nickname: String?
    let avatar: String?
    let captcha_required: Bool?
    let appid: String?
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

enum Signal {
    private struct Request: Encodable, Sendable {
        let action: String
        var cookie: String? = nil
        var room: String? = nil
        var rooms: [String]? = nil
        var channel: String? = nil
        var session: String? = nil
        var rtc_only: Bool? = nil
        var require_empty: Bool? = nil
        var phone_code: String? = nil
        var phone_num: String? = nil
        var code: String? = nil
        var password: String? = nil
        var ticket: String? = nil
        var randstr: String? = nil
        var qr: String? = nil
    }

    private struct Reply<T: Decodable>: Decodable {
        let data: T?
        let error: String?
    }

    private static func call<T: Decodable & Sendable>(_ input: Request, as type: T.Type) async throws -> T? {
        try await Task.detached(priority: .userInitiated) {
            let data = try JSONEncoder().encode(input)
            let json = String(decoding: data, as: UTF8.self)
            guard let pointer = json.withCString({ VDVoiceCall($0) }) else {
                throw VoiceError("信令服务未返回数据")
            }
            defer { VDVoiceFree(pointer) }
            let response = Data(bytes: pointer, count: strlen(pointer))
            let reply = try JSONDecoder().decode(Reply<T>.self, from: response)
            if let error = reply.error { throw VoiceError(error) }
            return reply.data
        }.value
    }

    static func rooms(cookie: String) async throws -> [VoiceRoom] {
        try await call(Request(action: "rooms", cookie: cookie), as: [VoiceRoom].self) ?? []
    }

    static func channels(in room: String, cookie: String) async throws -> [VoiceChannel] {
        try await call(Request(action: "channels", cookie: cookie, room: room), as: [VoiceChannel].self) ?? []
    }

    static func profile(cookie: String, rooms: [String]) async throws -> AccountProfile? {
        try await call(Request(action: "profile", cookie: cookie, rooms: rooms), as: AccountProfile.self)
    }

    static func sendSMS(phoneCode: String, phoneNum: String, ticket: String = "", randstr: String = "") async throws -> SMSSendResult {
        guard let value = try await call(
            Request(action: "login_sms_send", phone_code: phoneCode, phone_num: phoneNum,
                    ticket: ticket.isEmpty ? nil : ticket, randstr: randstr.isEmpty ? nil : randstr),
            as: SMSSendResult.self
        ) else { throw VoiceError("发送验证码无响应") }
        return value
    }

    static func loginSMS(phoneCode: String, phoneNum: String, code: String, ticket: String = "", randstr: String = "") async throws -> AccountLoginResult {
        guard let value = try await call(
            Request(action: "login_sms", phone_code: phoneCode, phone_num: phoneNum, code: code,
                    ticket: ticket.isEmpty ? nil : ticket, randstr: randstr.isEmpty ? nil : randstr),
            as: AccountLoginResult.self
        ) else { throw VoiceError("短信登录无响应") }
        return value
    }

    static func loginPassword(phoneCode: String, phoneNum: String, password: String, ticket: String = "", randstr: String = "") async throws -> AccountLoginResult {
        guard let value = try await call(
            Request(action: "login_password", phone_code: phoneCode, phone_num: phoneNum, password: password,
                    ticket: ticket.isEmpty ? nil : ticket, randstr: randstr.isEmpty ? nil : randstr),
            as: AccountLoginResult.self
        ) else { throw VoiceError("密码登录无响应") }
        return value
    }

    static func fetchLoginQR() async throws -> QRLoginInfo {
        guard let value = try await call(Request(action: "login_qr"), as: QRLoginInfo.self) else {
            throw VoiceError("未获取到登录二维码")
        }
        return value
    }

    static func pollLoginQR(_ qr: String) async throws -> QRPollResult {
        guard let value = try await call(Request(action: "login_qr_poll", qr: qr), as: QRPollResult.self) else {
            throw VoiceError("查询扫码状态无响应")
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
        return (try? await call(Request(action: "changed", session: session), as: Bool.self)) == true
    }

    static func active(_ session: String) async -> Bool {
        guard !session.isEmpty else { return false }
        return (try? await call(Request(action: "status", session: session), as: Bool.self)) == true
    }

    static func leave(_ session: String) async {
        guard !session.isEmpty else { return }
        _ = try? await call(Request(action: "leave", session: session), as: Bool.self)
    }
}
