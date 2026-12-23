import Darwin
import Foundation
import ImageIO
import Security

enum BroadcastIPC {
    static let magic: UInt32 = 0x5644_4243 // "VDBC"
    static let version: UInt8 = 3
    static let headerSize: Int = 12
    static let videoMetaSize: Int = 22
    static let maxLongEdgeBound: Int = 1920
    static let maxShortEdgeBound: Int = 1080
    static let maxPayloadBytes: Int = 4 * 1024 * 1024 // 1920*1080*1.5 + meta ~= 3.11 MB
    static let tokenLength: Int = 16
    static let socketFileName: String = "vd.sock"
    static let sessionFileName: String = "vd-session.json"
}

enum BroadcastPacketType: UInt8 {
    case hello = 1
    case config = 2
    case videoFrame = 3
    case audioApp = 4
    case stop = 5
    case reject = 6
    case pause = 7
    case resume = 8
}

enum BroadcastAcceptDecision {
    case accept(BroadcastShareConfig)
    case reject(String)
}

struct BroadcastSessionTicket: Codable {
    let tokenHex: String
    let expiresAt: TimeInterval
}

enum BroadcastSharedAuth {
    private static func candidateGroupIDs() -> [String] {
        var ids: [String] = []
        if let bid = Bundle.main.bundleIdentifier {
            if bid.hasSuffix(".BroadcastUpload") {
                let hostID = String(bid.dropLast(".BroadcastUpload".count))
                if !hostID.isEmpty { ids.append("group." + hostID) }
            } else {
                ids.append("group." + bid)
            }
        }
        if !ids.contains("group.org.voicedesk.mobile") {
            ids.append("group.org.voicedesk.mobile")
        }
        return ids
    }

    static func sharedContainerURL() -> URL? {
        for gid in candidateGroupIDs() {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: gid) {
                return url
            }
        }
        return nil
    }

    static func socketPath() -> String? {
        guard let dir = sharedContainerURL() else { return nil }
        let path = dir.appendingPathComponent(BroadcastIPC.socketFileName).path
        // Darwin sockaddr_un.sun_path max length is 104 bytes including NUL terminator.
        guard path.utf8.count < 103 else { return nil }
        return path
    }

    static func generateToken() -> Data {
        var bytes = [UInt8](repeating: 0, count: BroadcastIPC.tokenLength)
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if rc != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func dataFromHex(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count == BroadcastIPC.tokenLength * 2 else { return nil }
        var out = Data(capacity: BroadcastIPC.tokenLength)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let hi = hexVal(chars[i]), let lo = hexVal(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
        }
        return out
    }

    private static func hexVal(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    static func writeTicket(token: Data, ttlSeconds: TimeInterval = 90) -> Bool {
        guard let dir = sharedContainerURL() else { return false }
        let ticket = BroadcastSessionTicket(
            tokenHex: hexString(token),
            expiresAt: Date().timeIntervalSince1970 + ttlSeconds
        )
        guard let encoded = try? JSONEncoder().encode(ticket) else { return false }
        let fileURL = dir.appendingPathComponent(BroadcastIPC.sessionFileName)
        do {
            try encoded.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func readTicket() -> BroadcastSessionTicket? {
        guard let dir = sharedContainerURL() else { return nil }
        let fileURL = dir.appendingPathComponent(BroadcastIPC.sessionFileName)
        guard let data = try? Data(contentsOf: fileURL),
              let ticket = try? JSONDecoder().decode(BroadcastSessionTicket.self, from: data),
              ticket.expiresAt > Date().timeIntervalSince1970 else {
            return nil
        }
        return ticket
    }

    static func clearTicketAndSocket() {
        guard let dir = sharedContainerURL() else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(BroadcastIPC.sessionFileName))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(BroadcastIPC.socketFileName))
    }
}

struct BroadcastShareConfig: Equatable, Sendable {
    var maxLongEdge: UInt16
    var maxShortEdge: UInt16
    var fps: UInt8
    var shareAudio: Bool

    static let defaultConfig = BroadcastShareConfig(
        maxLongEdge: 1280,
        maxShortEdge: 720,
        fps: 30,
        shareAudio: true
    )

    func encode(echoToken: Data = Data()) -> Data {
        var data = Data(capacity: 6 + echoToken.count)
        var longBE = maxLongEdge.bigEndian
        var shortBE = maxShortEdge.bigEndian
        data.append(Data(bytes: &longBE, count: 2))
        data.append(Data(bytes: &shortBE, count: 2))
        data.append(fps)
        data.append(shareAudio ? 1 : 0)
        if !echoToken.isEmpty {
            data.append(echoToken)
        }
        return data
    }

    static func decode(_ data: Data) -> (config: BroadcastShareConfig, echoToken: Data)? {
        guard data.count >= 6 else { return nil }
        let longEdge = Int((UInt16(data[0]) << 8) | UInt16(data[1]))
        let shortEdge = Int((UInt16(data[2]) << 8) | UInt16(data[3]))
        let fps = Int(data[4])
        let shareAudio = data[5] != 0
        guard longEdge >= 160, longEdge <= BroadcastIPC.maxLongEdgeBound,
              shortEdge >= 160, shortEdge <= BroadcastIPC.maxShortEdgeBound,
              shortEdge <= longEdge,
              fps >= 10, fps <= 60 else {
            return nil
        }
        let token = data.count >= 6 + BroadcastIPC.tokenLength
            ? data.subdata(in: 6..<(6 + BroadcastIPC.tokenLength))
            : Data()
        return (
            BroadcastShareConfig(
                maxLongEdge: UInt16(longEdge),
                maxShortEdge: UInt16(shortEdge),
                fps: UInt8(fps),
                shareAudio: shareAudio
            ),
            token
        )
    }
}

enum BroadcastOrientation {
    /// Returns the clockwise rotation in degrees (0, 90, 180, 270) required to make
    /// a pixel buffer tagged with `orientation` visually upright.
    static func clockwiseDegrees(from orientation: CGImagePropertyOrientation) -> UInt16 {
        switch orientation {
        case .up, .upMirrored:
            return 0
        case .right, .rightMirrored:
            return 90
        case .down, .downMirrored:
            return 180
        case .left, .leftMirrored:
            return 270
        @unknown default:
            return 0
        }
    }

    static func scaledEvenDimensions(width: Int, height: Int, maxLongEdge: Int, maxShortEdge: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (2, 2) }
        let clampedLong = min(max(maxLongEdge, 160), BroadcastIPC.maxLongEdgeBound)
        let clampedShort = min(max(maxShortEdge, 160), BroadcastIPC.maxShortEdgeBound)
        let srcLong = Double(max(width, height))
        let srcShort = Double(min(width, height))
        let scale = min(1.0, min(Double(clampedLong) / srcLong, Double(clampedShort) / srcShort))
        let w = max(2, Int((Double(width) * scale).rounded()) & ~1)
        let h = max(2, Int((Double(height) * scale).rounded()) & ~1)
        return (w, h)
    }
}

enum BroadcastSocketIO {
    static func configureUnix(_ fd: Int32, bufferBytes: Int32 = 1024 * 1024) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bufSize = bufferBytes
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
    }

    static func makeUnixAddress(path: String) -> (addr: sockaddr_un, length: socklen_t)? {
        var addr = sockaddr_un()
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else { return nil }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                for i in 0..<utf8.count {
                    dst[i] = utf8[i]
                }
                dst[utf8.count] = 0
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 2
        let len = socklen_t(pathOffset + utf8.count + 1)
        addr.sun_len = UInt8(len)
        return (addr, len)
    }

    static func setTimeout(_ fd: Int32, milliseconds: Int, option: Int32) {
        let sec = milliseconds / 1000
        let usec = Int32((milliseconds % 1000) * 1000)
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        _ = setsockopt(fd, SOL_SOCKET, option, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let written = Darwin.send(fd, bytes.advanced(by: offset), count - offset, 0)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    static func readExact(fd: Int32, into buffer: UnsafeMutableRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.recv(fd, buffer.advanced(by: offset), count - offset, 0)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    static func encodeHeader(type: BroadcastPacketType, payloadLength: Int) -> [UInt8] {
        let m = BroadcastIPC.magic
        let len = UInt32(payloadLength)
        return [
            UInt8((m >> 24) & 0xFF),
            UInt8((m >> 16) & 0xFF),
            UInt8((m >> 8) & 0xFF),
            UInt8(m & 0xFF),
            type.rawValue,
            0,
            0,
            0,
            UInt8((len >> 24) & 0xFF),
            UInt8((len >> 16) & 0xFF),
            UInt8((len >> 8) & 0xFF),
            UInt8(len & 0xFF)
        ]
    }

    static func sendPacket(fd: Int32, type: BroadcastPacketType, payload: Data = Data()) -> Bool {
        guard payload.count <= BroadcastIPC.maxPayloadBytes else { return false }
        let header = encodeHeader(type: type, payloadLength: payload.count)
        let okHeader = header.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return writeAll(fd: fd, bytes: base, count: raw.count)
        }
        guard okHeader else { return false }
        if payload.isEmpty { return true }
        return payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return writeAll(fd: fd, bytes: base, count: raw.count)
        }
    }

    static func readPacket(fd: Int32) -> (type: BroadcastPacketType, payload: Data)? {
        var header = [UInt8](repeating: 0, count: BroadcastIPC.headerSize)
        let okHeader = header.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return readExact(fd: fd, into: base, count: BroadcastIPC.headerSize)
        }
        guard okHeader else { return nil }
        let magic = (UInt32(header[0]) << 24) | (UInt32(header[1]) << 16) | (UInt32(header[2]) << 8) | UInt32(header[3])
        guard magic == BroadcastIPC.magic, let type = BroadcastPacketType(rawValue: header[4]) else { return nil }
        let len = Int((UInt32(header[8]) << 24) | (UInt32(header[9]) << 16) | (UInt32(header[10]) << 8) | UInt32(header[11]))
        guard len >= 0, len <= BroadcastIPC.maxPayloadBytes else { return nil }
        if len == 0 { return (type, Data()) }
        var payload = Data(count: len)
        let okPayload = payload.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return readExact(fd: fd, into: base, count: len)
        }
        guard okPayload else { return nil }
        return (type, payload)
    }
}
