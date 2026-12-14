import Foundation
import Security

enum TicketStore {
    static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "VoiceDesk.RTC", kSecAttrAccount as String: id]
    }
    static func read(_ id: String) -> Data? {
        var q = query(id)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }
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
}

struct Ticket: Codable {
    let user_id, room_id, channel_id, provider, app_id, token, expire_at: String
    func valid(user: String, room: String, channel: String) -> Bool {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let end = format.date(from: expire_at) ?? ISO8601DateFormatter().date(from: expire_at)
        return provider == "volc" && user_id == user && room_id == room && channel_id == channel &&
            !app_id.isEmpty && !token.isEmpty && (end?.timeIntervalSinceNow ?? 0) > 60
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum TicketResolver {
    private static func remote(_ address: String, key: String, user: String, room: String, channel: String) async -> Ticket? {
        guard var url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        let prefix = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        url.path = "/" + ([prefix, "api/remote/credential"].filter { !$0.isEmpty }.joined(separator: "/"))
        url.queryItems = [URLQueryItem(name: "user_id", value: user), URLQueryItem(name: "room_id", value: room),
                          URLQueryItem(name: "channel_id", value: channel)]
        guard let endpoint = url.url else { return nil }
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 3
        if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        struct Reply: Decodable { let found: Bool; let credential: Ticket? }
        guard let (data, response) = try? await session.data(for: req), (response as? HTTPURLResponse)?.statusCode == 200,
              let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.found,
              let ticket = reply.credential, ticket.valid(user: user, room: room, channel: channel) else { return nil }
        return ticket
    }
    struct Candidate {
        let ticket: Ticket
        let source: String
    }

    static func cached(user: String, room: String, channel: String, address: String, key: String) async -> Candidate? {
        let id = [user, room, channel].joined(separator: ":")
        if let data = TicketStore.read(id), let local = try? JSONDecoder().decode(Ticket.self, from: data),
           local.valid(user: user, room: room, channel: channel) {
            return Candidate(ticket: local, source: "本机缓存")
        }
        if !address.isEmpty, let found = await remote(address, key: key, user: user, room: room, channel: channel) {
            return Candidate(ticket: found, source: "远端缓存")
        }
        return nil
    }

    static func select(_ candidate: Candidate?, live: Credentials, room: String) -> Credentials {
        let chosen: Ticket
        let source: String
        if let candidate, candidate.ticket.app_id == live.app_id,
           candidate.ticket.valid(user: live.user_id, room: room, channel: live.channel_id) {
            chosen = candidate.ticket
            source = candidate.source
        } else {
            chosen = Ticket(user_id: live.user_id, room_id: room, channel_id: live.channel_id, provider: "volc", app_id: live.app_id,
                            token: live.token, expire_at: ISO8601DateFormatter().string(from: Date().addingTimeInterval(41400)))
            source = "本机实时"
        }
        let id = [live.user_id, room, live.channel_id].joined(separator: ":")
        if let data = try? JSONEncoder().encode(chosen) { TicketStore.save(data, id: id) }
        return Credentials(session_id: live.session_id, channel_id: live.channel_id, user_id: live.user_id,
                           app_id: chosen.app_id, token: chosen.token, source: source)
    }
}
