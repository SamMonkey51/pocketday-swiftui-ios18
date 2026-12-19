import Foundation
import Security

enum TicketStore {
    static let service = "VoiceDesk.RTC"

    static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id]
    }

    static func read(_ id: String) -> Data? {
        var q = query(id)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    static func remove(_ id: String) -> Bool {
        let status = SecItemDelete(query(id) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    @discardableResult
    static func save(_ data: Data, id: String) -> Bool {
        let q = query(id)
        let fields: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(q as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(q.merging(fields) { _, rhs in rhs } as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func ticketID(user: String, room: String, channel: String) -> String {
        [user, room, channel].joined(separator: ":")
    }

    @discardableResult
    static func saveTicket(_ ticket: Ticket) -> Bool {
        guard let data = try? JSONEncoder().encode(ticket) else { return false }
        return save(data, id: ticketID(user: ticket.user_id, room: ticket.room_id, channel: ticket.channel_id))
    }

    static func readTicket(user: String, room: String, channel: String) -> Ticket? {
        let id = ticketID(user: user, room: room, channel: channel)
        guard let data = read(id), let ticket = try? JSONDecoder().decode(Ticket.self, from: data) else { return nil }
        if !ticket.valid(user: user, room: room, channel: channel) {
            if (ticket.expireDate?.timeIntervalSinceNow ?? 0) <= 0 { remove(id) }
            return nil
        }
        return ticket
    }

    @discardableResult
    static func removeTicket(user: String, room: String, channel: String) -> Bool {
        remove(ticketID(user: user, room: room, channel: channel))
    }

    static func allTickets(user: String) -> [Ticket] {
        guard !user.isEmpty else { return [] }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let rows = result as? [[String: Any]] else { return [] }
        let prefix = user + ":"
        var tickets = [Ticket]()
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  account.hasPrefix(prefix),
                  let data = row[kSecValueData as String] as? Data,
                  let ticket = try? JSONDecoder().decode(Ticket.self, from: data) else { continue }
            if ticket.valid(user: user, room: ticket.room_id, channel: ticket.channel_id) {
                tickets.append(ticket)
            } else if (ticket.expireDate?.timeIntervalSinceNow ?? 0) <= 0 {
                remove(account)
            }
        }
        return tickets.sorted { ($0.room_id, $0.channel_id) < ($1.room_id, $1.channel_id) }
    }

    static func clearTickets(user: String) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let rows = result as? [[String: Any]] else { return }
        let prefix = user.isEmpty ? nil : user + ":"
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  account.contains(":") else { continue }
            if let prefix, !account.hasPrefix(prefix) { continue }
            remove(account)
        }
    }
}

struct Ticket: Codable, Sendable, Identifiable {
    static let ttl: TimeInterval = 41400 // 11.5 hours, matching desktop credentialTTL

    let user_id, room_id, channel_id, provider, app_id, token, expire_at: String

    var id: String { "\(room_id):\(channel_id)" }

    var expireDate: Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFrac.date(from: expire_at) ?? ISO8601DateFormatter().date(from: expire_at)
    }

    var remainingSeconds: Int {
        max(0, Int(expireDate?.timeIntervalSinceNow ?? 0))
    }

    func valid(user: String, room: String, channel: String) -> Bool {
        provider == "volc" && user_id == user && room_id == room && channel_id == channel &&
            !app_id.isEmpty && !token.isEmpty && (expireDate?.timeIntervalSinceNow ?? 0) > 60
    }

    static func make(user: String, room: String, channel: String, app: String, token: String,
                     expireAt: Date = Date().addingTimeInterval(ttl)) -> Ticket {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime]
        return Ticket(user_id: user, room_id: room, channel_id: channel, provider: "volc",
                      app_id: app, token: token, expire_at: format.string(from: expireAt))
    }
}

struct RemoteChannelTarget: Codable, Sendable, Identifiable, Equatable {
    let room_id: String
    let channel_id: String
    let label: String?
    var id: String { "\(room_id):\(channel_id)" }
}

struct RemoteScheduleState: Decodable, Sendable, Identifiable {
    let room_id: String
    let channel_id: String
    let label: String?
    let status: String
    let message: String
    let occupants: Int?
    let remaining_seconds: Int?
    var id: String { "\(room_id):\(channel_id)" }
}

struct RemoteCredentialSummary: Decodable, Sendable, Identifiable {
    let user_id: String
    let room_id: String
    let channel_id: String
    let remaining_seconds: Int
    let valid: Bool
    var id: String { "\(room_id):\(channel_id)" }
}

struct RemoteServerStatus: Decodable, Sendable {
    let cookie_saved: Bool
    let user_id: String?
    let refresh_before_minutes: Int?
    let channels: [RemoteChannelTarget]?
    let schedules: [RemoteScheduleState]?
    let credentials: [RemoteCredentialSummary]?
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum TicketResolver {
    static func baseComponents(_ raw: String) -> URLComponents? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized: String
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            normalized = trimmed
        } else if trimmed.hasPrefix("[") {
            normalized = "http://" + trimmed
        } else {
            let colons = trimmed.filter { $0 == ":" }.count
            if colons > 1 {
                normalized = "http://[\(trimmed)]:18790"
            } else if colons == 1 {
                normalized = "http://" + trimmed
            } else {
                normalized = "http://" + trimmed + ":18790"
            }
        }
        guard let url = URLComponents(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func makeEndpoint(_ address: String, path: String, query: [URLQueryItem] = []) -> URL? {
        guard var url = baseComponents(address) else { return nil }
        let prefix = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        url.path = "/" + [prefix, suffix].filter { !$0.isEmpty }.joined(separator: "/")
        url.queryItems = query.isEmpty ? nil : query
        return url.url
    }

    private static func send(_ address: String, key: String, method: String, path: String,
                             query: [URLQueryItem] = [], body: Data? = nil, timeout: TimeInterval = 5) async throws -> (Data, Int) {
        guard let endpoint = makeEndpoint(address, path: path, query: query) else {
            throw VoiceError("远端服务器地址格式无效")
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = method
        req.timeoutInterval = timeout
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            req.setValue("Bearer " + trimmedKey, forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code < 200 || code >= 300 {
            if let err = try? JSONDecoder().decode([String: String].self, from: data),
               let message = err["error"], !message.isEmpty {
                throw VoiceError(message)
            }
            throw VoiceError("远端服务返回 HTTP \(code)")
        }
        return (data, code)
    }

    static func fetchRemoteCredential(address: String, key: String, user: String, room: String, channel: String) async -> Ticket? {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let query = [
            URLQueryItem(name: "user_id", value: user),
            URLQueryItem(name: "room_id", value: room),
            URLQueryItem(name: "channel_id", value: channel)
        ]
        struct Reply: Decodable { let found: Bool; let credential: Ticket? }
        guard let (data, _) = try? await send(address, key: key, method: "GET", path: "api/remote/credential", query: query, timeout: 3.5),
              let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.found, let ticket = reply.credential,
              ticket.valid(user: user, room: room, channel: channel) else { return nil }
        return ticket
    }

    static func deleteRemoteCredential(address: String, key: String, user: String, room: String, channel: String) async {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let query = [
            URLQueryItem(name: "user_id", value: user),
            URLQueryItem(name: "room_id", value: room),
            URLQueryItem(name: "channel_id", value: channel)
        ]
        _ = try? await send(address, key: key, method: "DELETE", path: "api/remote/credential", query: query, timeout: 4)
    }

    static func fetchRemoteStatus(address: String, key: String) async throws -> RemoteServerStatus {
        let (data, _) = try await send(address, key: key, method: "GET", path: "api/remote/status", timeout: 6)
        return try JSONDecoder().decode(RemoteServerStatus.self, from: data)
    }

    static func syncCookie(address: String, key: String, cookie: String) async throws {
        let body = try JSONEncoder().encode(["cookie": cookie])
        _ = try await send(address, key: key, method: "POST", path: "api/remote/cookie", body: body, timeout: 8)
    }

    static func triggerRemoteRefresh(address: String, key: String) async throws {
        _ = try await send(address, key: key, method: "POST", path: "api/remote/refresh", body: Data("{}".utf8), timeout: 8)
    }

    static func setRemoteChannel(address: String, key: String, target: RemoteChannelTarget, include: Bool) async throws {
        struct ConfigBody: Codable {
            var channels: [RemoteChannelTarget]
            var refresh_before_minutes: Int?
        }
        let (data, _) = try await send(address, key: key, method: "GET", path: "api/remote/config", timeout: 6)
        var config = (try? JSONDecoder().decode(ConfigBody.self, from: data)) ?? ConfigBody(channels: [], refresh_before_minutes: nil)
        config.channels.removeAll { $0.room_id == target.room_id && $0.channel_id == target.channel_id }
        if include {
            config.channels.append(target)
        }
        let encoded = try JSONEncoder().encode(config)
        _ = try await send(address, key: key, method: "PUT", path: "api/remote/config", body: encoded, timeout: 8)
    }

    /// Priority 1: Local Keychain cache (0 signaling).
    /// Priority 2: Remote token-server cache (0 signaling, persisted to Keychain).
    static func cached(user: String, room: String, channel: String, address: String, key: String) async -> Credentials? {
        guard !user.isEmpty else { return nil }
        if let local = TicketStore.readTicket(user: user, room: room, channel: channel) {
            return Credentials(session_id: "", channel_id: local.channel_id, user_id: local.user_id,
                               app_id: local.app_id, token: local.token,
                               source: "本机缓存 · 零痕迹", expireAt: local.expireDate)
        }
        if let remote = await fetchRemoteCredential(address: address, key: key, user: user, room: room, channel: channel) {
            TicketStore.saveTicket(remote)
            return Credentials(session_id: "", channel_id: remote.channel_id, user_id: remote.user_id,
                               app_id: remote.app_id, token: remote.token,
                               source: "远端缓存 · 零痕迹", expireAt: remote.expireDate)
        }
        return nil
    }

    @discardableResult
    static func storeLive(_ live: Credentials, room: String) -> Date {
        let expireAt = Date().addingTimeInterval(Ticket.ttl)
        let ticket = Ticket.make(user: live.user_id, room: room, channel: live.channel_id,
                                 app: live.app_id, token: live.token, expireAt: expireAt)
        TicketStore.saveTicket(ticket)
        return expireAt
    }

    static func formatRemaining(_ seconds: Int) -> String {
        if seconds <= 0 { return "已过期" }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 { return "\(hours) 小时 \(minutes) 分钟" }
        return "\(max(1, minutes)) 分钟"
    }
}
