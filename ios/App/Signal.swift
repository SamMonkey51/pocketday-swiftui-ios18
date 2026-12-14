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
    let session_id: String
    let channel_id: String
    let user_id: String
    let app_id: String
    let token: String
    var source: String? = nil
}

enum Signal {
    private struct Reply<T: Decodable>: Decodable {
        let data: T?
        let error: String?
    }

    private static func call<T: Decodable & Sendable>(_ input: [String: String], as type: T.Type) async throws -> T? {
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
        try await call(["action": "rooms", "cookie": cookie], as: [VoiceRoom].self) ?? []
    }

    static func channels(in room: String, cookie: String) async throws -> [VoiceChannel] {
        try await call(["action": "channels", "room": room, "cookie": cookie], as: [VoiceChannel].self) ?? []
    }

    static func join(room: String, channel: String, cookie: String) async throws -> Credentials {
        guard let value = try await call(["action": "join", "room": room, "channel": channel, "cookie": cookie],
                                         as: Credentials.self) else { throw VoiceError("频道未返回语音凭据") }
        return value
    }

    static func rosterChanged(_ session: String) async -> Bool {
        (try? await call(["action": "changed", "session": session], as: Bool.self)) == true
    }

    static func active(_ session: String) async -> Bool {
        (try? await call(["action": "status", "session": session], as: Bool.self)) == true
    }

    static func leave(_ session: String) async {
        _ = try? await call(["action": "leave", "session": session], as: Bool.self)
    }
}
