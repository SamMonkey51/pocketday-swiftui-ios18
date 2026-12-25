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
        guard !user.isEmpty else { return }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let rows = result as? [[String: Any]] else { return }
        let prefix = user + ":"
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  account.contains(":") else { continue }
            if !account.hasPrefix(prefix) { continue }
            remove(account)
        }
    }

    // MARK: - OOPZ Auth & 46h Credential Cache

    static func readOopzAuth() -> OopzAuthRecord? {
        guard let data = read("oopz_auth") else { return nil }
        return try? JSONDecoder().decode(OopzAuthRecord.self, from: data)
    }

    @discardableResult
    static func saveOopzAuth(_ record: OopzAuthRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return save(data, id: "oopz_auth")
    }

    @discardableResult
    static func clearOopzAuth() -> Bool {
        remove("oopz_auth")
    }

    static func oopzTicketID(user: String, area: String, channel: String) -> String {
        "oopz:" + [user, area, channel].joined(separator: ":")
    }

    @discardableResult
    static func saveOopzTicket(_ ticket: Ticket) -> Bool {
        guard let data = try? JSONEncoder().encode(ticket) else { return false }
        return save(data, id: oopzTicketID(user: ticket.user_id, area: ticket.room_id, channel: ticket.channel_id))
    }

    static func readOopzTicket(user: String, area: String, channel: String) -> Ticket? {
        let id = oopzTicketID(user: user, area: area, channel: channel)
        guard let data = read(id), let ticket = try? JSONDecoder().decode(Ticket.self, from: data) else { return nil }
        if !ticket.validOopz(user: user, area: area, channel: channel) {
            if (ticket.expireDate?.timeIntervalSinceNow ?? 0) <= 0 { remove(id) }
            return nil
        }
        return ticket
    }

    @discardableResult
    static func removeOopzTicket(user: String, area: String, channel: String) -> Bool {
        remove(oopzTicketID(user: user, area: area, channel: channel))
    }

    static func allOopzTickets(user: String) -> [Ticket] {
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
        let prefix = "oopz:" + user + ":"
        var tickets = [Ticket]()
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  account.hasPrefix(prefix),
                  let data = row[kSecValueData as String] as? Data,
                  let ticket = try? JSONDecoder().decode(Ticket.self, from: data) else { continue }
            if ticket.validOopz(user: user, area: ticket.room_id, channel: ticket.channel_id) {
                tickets.append(ticket)
            } else if (ticket.expireDate?.timeIntervalSinceNow ?? 0) <= 0 {
                remove(account)
            }
        }
        return tickets.sorted { ($0.room_id, $0.channel_id) < ($1.room_id, $1.channel_id) }
    }

    static func clearOopzTickets(user: String) {
        guard !user.isEmpty else { return }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let rows = result as? [[String: Any]] else { return }
        let prefix = "oopz:" + user + ":"
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  account.hasPrefix(prefix) else { continue }
            remove(account)
        }
    }
}

struct Ticket: Codable, Sendable, Identifiable {
    static let ttl: TimeInterval = 41400 // 11.5 hours, matching desktop credentialTTL
    static let oopzTTL: TimeInterval = 165600 // 46 hours

    let user_id: String
    let room_id: String
    let channel_id: String
    let provider: String?
    let app_id: String
    let token: String
    let expire_at: String
    var rtc_room_id: String? = nil
    var rtc_user_id: String? = nil
    var rtc_join_user_id: String? = nil
    var pid: String? = nil

    var isOopz: Bool {
        let p = (provider ?? "volc").lowercased()
        return p == "agora" || p == "trtc"
    }

    var id: String { "\(isOopz ? "oopz:" : "")\(room_id):\(channel_id)" }

    /// Parses RFC3339 and Go/C++ RFC3339Nano timestamps (e.g. 2026-12-20T09:50:12.123456789+08:00).
    /// Apple's ISO8601DateFormatter fails on >3 fractional digits, so we strip sub-second digits first.
    static func parseRFC3339(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        var cleaned = s
        if let dot = s.firstIndex(of: ".") {
            var end = s.index(after: dot)
            while end < s.endIndex && s[end].isNumber {
                end = s.index(after: end)
            }
            cleaned = String(s[..<dot]) + String(s[end...])
        }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.date(from: cleaned)
    }

    var expireDate: Date? {
        Self.parseRFC3339(expire_at)
    }

    var remainingSeconds: Int {
        max(0, Int(expireDate?.timeIntervalSinceNow ?? 0))
    }

    func valid(user: String, room: String, channel: String) -> Bool {
        let prov = (provider ?? "volc").trimmingCharacters(in: .whitespacesAndNewlines)
        let providerOK = prov.isEmpty || prov == "volc"
        let userOK = user.isEmpty || user_id == user
        return providerOK && userOK && room_id == room && channel_id == channel &&
            !app_id.isEmpty && !token.isEmpty && (expireDate?.timeIntervalSinceNow ?? 0) > 60
    }

    func validOopz(user: String, area: String, channel: String) -> Bool {
        let prov = (provider ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let providerOK = prov == "agora" || prov == "trtc"
        let userOK = user.isEmpty || user_id == user
        return providerOK && userOK && room_id == area && channel_id == channel &&
            !app_id.isEmpty && !token.isEmpty && (expireDate?.timeIntervalSinceNow ?? 0) > 60
    }

    static func make(user: String, room: String, channel: String, app: String, token: String,
                     expireAt: Date = Date().addingTimeInterval(ttl)) -> Ticket {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime]
        return Ticket(user_id: user, room_id: room, channel_id: channel, provider: "volc",
                      app_id: app, token: token, expire_at: format.string(from: expireAt))
    }

    static func makeOopz(user: String, area: String, channel: String, provider: String,
                         app: String, token: String, rtcRoomID: String, rtcUserID: String,
                         pid: String, expireAt: Date, rtcJoinUserID: String? = nil) -> Ticket {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime]
        return Ticket(user_id: user, room_id: area, channel_id: channel, provider: provider,
                      app_id: app, token: token, expire_at: format.string(from: expireAt),
                      rtc_room_id: rtcRoomID, rtc_user_id: rtcUserID, rtc_join_user_id: rtcJoinUserID, pid: pid)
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

enum CacheLookupResult: Sendable {
    case hit(Credentials)
    case miss
    case remoteFailed(String)
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum TicketResolver {
    static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if lower == "localhost" || lower.hasSuffix(".local") || lower == "::1" {
            return true
        }
        if lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd") {
            return lower.contains(":")
        }
        let parts = lower.split(separator: ".")
        if parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]),
           let c = Int(parts[2]), let d = Int(parts[3]),
           (0...255).contains(a), (0...255).contains(b), (0...255).contains(c), (0...255).contains(d) {
            if a == 127 || a == 10 { return true }
            if a == 192 && b == 168 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 169 && b == 254 { return true }
            if a == 100 && (64...127).contains(b) { return true } // Tailscale / CGNAT
        }
        return false
    }

    static func baseComponents(_ raw: String) -> URLComponents? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized: String
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            normalized = trimmed
        } else if trimmed.hasPrefix("[") {
            let hostPart = trimmed.split(separator: "]", maxSplits: 1).first.map(String.init) ?? trimmed
            let scheme = isPrivateOrLocalHost(hostPart) ? "http://" : "https://"
            normalized = scheme + trimmed
        } else {
            let colons = trimmed.filter { $0 == ":" }.count
            if colons > 1 {
                let scheme = isPrivateOrLocalHost(trimmed) ? "http://" : "https://"
                normalized = scheme + "[\(trimmed)]:18790"
            } else if colons == 1 {
                let hostPart = String(trimmed.split(separator: ":", maxSplits: 1).first ?? "")
                let scheme = isPrivateOrLocalHost(hostPart) ? "http://" : "https://"
                normalized = scheme + trimmed
            } else {
                let hostPart = String(trimmed.split(separator: "/", maxSplits: 1).first ?? "")
                if isPrivateOrLocalHost(hostPart) {
                    normalized = "http://" + trimmed + ":18790"
                } else {
                    normalized = "https://" + trimmed
                }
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

    private static func send(_ address: String, key: String, user: String, method: String, path: String,
                             query: [URLQueryItem] = [], body: Data? = nil, timeout: TimeInterval = 8) async throws -> (Data, Int) {
        guard !user.isEmpty else { throw VoiceError("请先填写包含账号 UID 的 Cookie") }
        let scoped = [URLQueryItem(name: "user_id", value: user)] + query
        guard let endpoint = makeEndpoint(address, path: path, query: scoped) else {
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

    static func fetchRemoteCredentialStrict(address: String, key: String, user: String, room: String, channel: String) async throws -> Ticket? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let query = [
            URLQueryItem(name: "room_id", value: room),
            URLQueryItem(name: "channel_id", value: channel)
        ]
        struct Reply: Decodable { let found: Bool; let credential: Ticket? }
        let (data, _) = try await send(trimmed, key: key, user: user, method: "GET", path: "api/remote/credential", query: query, timeout: 8)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard reply.found, let ticket = reply.credential else { return nil }
        guard ticket.expireDate != nil else {
            throw VoiceError("远端凭据过期时间格式无法识别（\(ticket.expire_at)）")
        }
        guard ticket.valid(user: user, room: room, channel: channel) else {
            return nil
        }
        return ticket
    }

    static func fetchRemoteCredential(address: String, key: String, user: String, room: String, channel: String) async -> Ticket? {
        try? await fetchRemoteCredentialStrict(address: address, key: key, user: user, room: room, channel: channel)
    }

    static func deleteRemoteCredential(address: String, key: String, user: String, room: String, channel: String) async {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let query = [
            URLQueryItem(name: "room_id", value: room),
            URLQueryItem(name: "channel_id", value: channel)
        ]
        _ = try? await send(address, key: key, user: user, method: "DELETE", path: "api/remote/credential", query: query, timeout: 5)
    }

    static func fetchRemoteStatus(address: String, key: String, user: String) async throws -> RemoteServerStatus {
        let (data, _) = try await send(address, key: key, user: user, method: "GET", path: "api/remote/status", timeout: 8)
        let status = try JSONDecoder().decode(RemoteServerStatus.self, from: data)
        guard status.user_id == user, status.credentials?.allSatisfy({ $0.user_id == user }) != false else {
            throw VoiceError("远端返回了其他账号的数据，请检查服务端版本")
        }
        return status
    }

    static func syncCookie(address: String, key: String, user: String, cookie: String) async throws {
        guard let comps = baseComponents(address), let host = comps.host else {
            throw VoiceError("远端服务器地址格式无效")
        }
        if comps.scheme?.lowercased() == "http" && !isPrivateOrLocalHost(host) {
            throw VoiceError("为保护账号安全，向公网远端服务同步 Cookie 时必须使用 HTTPS")
        }
        let body = try JSONEncoder().encode(["cookie": cookie])
        struct Receipt: Decodable { let saved: Bool; let user_id: String }
        let (data, _) = try await send(address, key: key, user: user, method: "POST", path: "api/remote/cookie", body: body, timeout: 8)
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.saved, receipt.user_id == user else { throw VoiceError("远端未确认当前账号的同步结果") }
    }

    static func triggerRemoteRefresh(address: String, key: String, user: String) async throws {
        _ = try await send(address, key: key, user: user, method: "POST", path: "api/remote/refresh", body: Data("{}".utf8), timeout: 8)
    }

    static func setRemoteChannel(address: String, key: String, user: String, target: RemoteChannelTarget, include: Bool) async throws {
        struct ConfigBody: Codable {
            var channels: [RemoteChannelTarget]
            let refresh_before_minutes: Int

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                channels = try values.decode([RemoteChannelTarget]?.self, forKey: .channels) ?? []
                refresh_before_minutes = try values.decode(Int.self, forKey: .refresh_before_minutes)
            }
        }
        let (data, _) = try await send(address, key: key, user: user, method: "GET", path: "api/remote/config", timeout: 8)
        var config = try JSONDecoder().decode(ConfigBody.self, from: data)
        config.channels.removeAll { $0.room_id == target.room_id && $0.channel_id == target.channel_id }
        if include {
            config.channels.append(target)
        }
        let encoded = try JSONEncoder().encode(config)
        _ = try await send(address, key: key, user: user, method: "PUT", path: "api/remote/config", body: encoded, timeout: 8)
    }

    /// Priority 1: Local Keychain cache (0 signaling).
    /// Priority 2: Remote token-server cache (0 signaling, saved to Keychain).
    /// Errors from a configured remote server are surfaced explicitly instead of silently falling back to signaling.
    static func resolveCached(user: String, room: String, channel: String, address: String, key: String) async -> CacheLookupResult {
        if !user.isEmpty, let local = TicketStore.readTicket(user: user, room: room, channel: channel) {
            return .hit(Credentials(session_id: "", channel_id: local.channel_id, user_id: local.user_id,
                                    app_id: local.app_id, token: local.token,
                                    source: "本机缓存 · 零痕迹", expireAt: local.expireDate))
        }
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty else { return .miss }
        do {
            if let remote = try await fetchRemoteCredentialStrict(address: trimmedAddress, key: key, user: user, room: room, channel: channel) {
                let normalized = Ticket.make(user: remote.user_id, room: remote.room_id, channel: remote.channel_id,
                                             app: remote.app_id, token: remote.token,
                                             expireAt: remote.expireDate ?? Date().addingTimeInterval(Ticket.ttl))
                TicketStore.saveTicket(normalized)
                return .hit(Credentials(session_id: "", channel_id: remote.channel_id, user_id: remote.user_id,
                                        app_id: remote.app_id, token: remote.token,
                                        source: "远端缓存 · 零痕迹", expireAt: remote.expireDate))
            }
            return .miss
        } catch {
            return .remoteFailed(error.localizedDescription)
        }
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
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(max(1, minutes))m"
    }
}
