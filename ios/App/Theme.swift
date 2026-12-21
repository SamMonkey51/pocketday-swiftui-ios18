import SwiftUI
import UIKit

enum VDTheme {
    static let bg = Color(red: 0.059, green: 0.078, blue: 0.106)
    static let card = Color(red: 0.098, green: 0.133, blue: 0.180)
    static let cardElevated = Color(red: 0.129, green: 0.173, blue: 0.231)
    static let input = Color(red: 0.075, green: 0.102, blue: 0.141)
    static let border = Color.white.opacity(0.08)

    static let mint = Color(red: 0.204, green: 0.827, blue: 0.600)
    static let mintSoft = Color(red: 0.075, green: 0.220, blue: 0.192)
    static let mintBorder = Color(red: 0.157, green: 0.424, blue: 0.361)

    static let accent = Color(red: 0.353, green: 0.631, blue: 0.980)
    static let accentSoft = Color(red: 0.106, green: 0.180, blue: 0.290)

    static let amber = Color(red: 0.984, green: 0.749, blue: 0.141)
    static let amberSoft = Color(red: 0.227, green: 0.173, blue: 0.090)

    static let danger = Color(red: 0.973, green: 0.443, blue: 0.443)
    static let dangerSoft = Color(red: 0.247, green: 0.114, blue: 0.137)

    static let textPrimary = Color(red: 0.945, green: 0.961, blue: 0.976)
    static let textSecondary = Color(red: 0.580, green: 0.639, blue: 0.722)
}

struct VDCard<Content: View>: View {
    var padding: CGFloat = 14
    var background: Color = VDTheme.card
    var border: Color = VDTheme.border
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(border, lineWidth: 1)
            )
    }
}

struct VDPill: View {
    let text: String
    var icon: String? = nil
    var fg: Color = VDTheme.mint
    var bg: Color = VDTheme.mintSoft
    var border: Color = VDTheme.mintBorder

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
            }
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(bg, in: Capsule())
        .overlay(Capsule().strokeBorder(border, lineWidth: 0.8))
    }
}

@MainActor
final class VDAvatarCache {
    static let shared = VDAvatarCache()

    private static let volatileQueryKeys: Set<String> = [
        "sign", "signature", "t", "ts", "time", "timestamp", "expire", "expires", "auth_key", "token",
        "q-signature", "q-sign-time", "q-key-time", "q-sign-algorithm", "q-ak", "q-header-list", "q-url-param-list",
        "ossaccesskeyid", "x-oss-signature", "x-oss-date", "x-oss-expires", "x-oss-security-token",
        "x-amz-signature", "x-amz-date", "x-amz-expires", "x-amz-security-token"
    ]

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 300
        c.totalCostLimit = 40 * 1024 * 1024
        return c
    }()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: cfg)
    }()

    static func canonicalKey(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var comps = URLComponents(string: trimmed) else { return trimmed }
        if let items = comps.queryItems, !items.isEmpty {
            let kept = items
                .filter { !volatileQueryKeys.contains($0.name.lowercased()) }
                .sorted { $0.name < $1.name }
            comps.queryItems = kept.isEmpty ? nil : kept
        }
        comps.fragment = nil
        return comps.string ?? trimmed
    }

    func cachedImage(forKey key: String) -> UIImage? {
        guard !key.isEmpty else { return nil }
        return cache.object(forKey: key as NSString)
    }

    func load(urlString: String, canonicalKey key: String) async -> UIImage? {
        if let hit = cachedImage(forKey: key) { return hit }
        if let existing = inFlight[key] {
            return await existing.value
        }
        guard let url = URL(string: urlString) else { return nil }
        let task = Task<UIImage?, Never> {
            for attempt in 0..<2 {
                if Task.isCancelled { return nil }
                var req = URLRequest(url: url)
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                do {
                    let (data, resp) = try await session.data(for: req)
                    if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        if attempt == 0 {
                            try? await Task.sleep(for: .milliseconds(350))
                            continue
                        }
                        return nil
                    }
                    if let img = UIImage(data: data) {
                        let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                        cache.setObject(img, forKey: key as NSString, cost: max(cost, 1))
                        return img
                    }
                } catch {
                    if attempt == 0 && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(350))
                        continue
                    }
                }
            }
            return nil
        }
        inFlight[key] = task
        let result = await task.value
        if inFlight[key] == task {
            inFlight[key] = nil
        }
        return result
    }
}

struct VDAvatar: View {
    let address: String?
    let name: String
    var size: CGFloat = 40
    var cornerRadius: CGFloat? = nil

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String = ""

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius ?? size / 2, style: .continuous)
        let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = trimmed.isEmpty ? "" : VDAvatarCache.canonicalKey(for: trimmed)
        let displayedImage: UIImage? = {
            if !key.isEmpty, let cached = VDAvatarCache.shared.cachedImage(forKey: key) {
                return cached
            }
            if !key.isEmpty && loadedKey == key {
                return loadedImage
            }
            return nil
        }()
        // Only trigger reload when canonical key changes OR when image hasn't loaded yet and a fresher signed URL arrives.
        let loadToken = displayedImage != nil ? key : trimmed

        Group {
            if let img = displayedImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [VDTheme.mint.opacity(0.28), VDTheme.accent.opacity(0.28)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Text(String(name.prefix(1)).uppercased())
                        .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(VDTheme.textPrimary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .accessibilityHidden(true)
        .task(id: loadToken) {
            guard !trimmed.isEmpty, !key.isEmpty else {
                if loadedImage != nil {
                    loadedImage = nil
                    loadedKey = ""
                }
                return
            }
            if let cached = VDAvatarCache.shared.cachedImage(forKey: key) {
                loadedImage = cached
                loadedKey = key
                return
            }
            if let fetched = await VDAvatarCache.shared.load(urlString: trimmed, canonicalKey: key) {
                loadedImage = fetched
                loadedKey = key
            }
        }
    }
}

struct VDOccupancyPill: View {
    let count: Int

    var body: some View {
        if count > 0 {
            HStack(spacing: 5) {
                Circle()
                    .fill(VDTheme.mint)
                    .frame(width: 6, height: 6)
                Text("\(count) 人")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(VDTheme.mint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(VDTheme.mintSoft, in: Capsule())
        } else {
            Text("无人")
                .font(.caption.weight(.medium))
                .foregroundStyle(VDTheme.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.05), in: Capsule())
        }
    }
}

struct VDAvatarStack: View {
    let members: [VoiceChannel.Member]

    var body: some View {
        HStack(spacing: -8) {
            ForEach(Array(members.prefix(4).enumerated()), id: \.element.user_id) { index, member in
                VDAvatar(address: member.avatar, name: member.displayName, size: 24)
                    .overlay(Circle().strokeBorder(VDTheme.card, lineWidth: 2))
                    .zIndex(Double(4 - index))
            }
        }
    }
}
