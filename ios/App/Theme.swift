import SwiftUI
import UIKit
import Observation

enum Appearance: String, CaseIterable, Identifiable {
    case dark, light, hoshino, goldenglow, afternoon
    var id: String { rawValue }

    var title: String {
        switch self {
        case .dark: "深色主题"
        case .light: "浅色主题"
        case .hoshino: "星野 · 夏祭"
        case .goldenglow: "澄闪 · 盛夏"
        case .afternoon: "澄闪 · 午后"
        }
    }

    var artwork: String? {
        switch self {
        case .hoshino: "hoshino"
        case .goldenglow, .afternoon: rawValue
        default: nil
        }
    }

    var palette: Palette {
        switch self {
        case .dark: .dark
        case .light: .light
        case .hoshino: .hoshino
        case .goldenglow: .goldenglow
        case .afternoon: .afternoon
        }
    }
}

private extension Color {
    init(rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

struct Palette {
    let bg, card, elevated, input, primary, secondary, action, accent: Color

    static let dark = Palette(bg: Color(rgb: 0x0F141B), card: Color(rgb: 0x19222E),
                              elevated: Color(rgb: 0x212C3B), input: Color(rgb: 0x131A24),
                              primary: Color(rgb: 0xF1F5F9), secondary: Color(rgb: 0x94A3B8),
                              action: Color(rgb: 0x34D399), accent: Color(rgb: 0x5AA1FA))
    static let light = Palette(bg: Color(rgb: 0xEEF2F8), card: .white,
                               elevated: Color(rgb: 0xFBFDFF), input: Color(rgb: 0xEAF0F8),
                               primary: Color(rgb: 0x141E30), secondary: Color(rgb: 0x54647B),
                               action: Color(rgb: 0x08745A), accent: Color(rgb: 0x1966AD))
    static let hoshino = Palette(bg: Color(rgb: 0xEAF4FB), card: Color(rgb: 0xFAFDFF).opacity(0.90),
                                 elevated: Color(rgb: 0xF4FAFF), input: Color(rgb: 0xE6F0F8),
                                 primary: Color(rgb: 0x281D33), secondary: Color(rgb: 0x6D5876),
                                 action: Color(rgb: 0x266593), accent: Color(rgb: 0xA6396E))
    static let afternoon = Palette(bg: Color(rgb: 0xF7F0F3), card: Color(rgb: 0xFFFBFA).opacity(0.89),
                                   elevated: Color(rgb: 0xFFF9F6), input: Color(rgb: 0xF3E8EA),
                                   primary: Color(rgb: 0x302839), secondary: Color(rgb: 0x685B70),
                                   action: Color(rgb: 0x97435A), accent: Color(rgb: 0x595383))
    static let goldenglow = Palette(bg: Color(rgb: 0xECF9FC), card: Color(rgb: 0xF8FDFF).opacity(0.90),
                                    elevated: Color(rgb: 0xF4FCFE), input: Color(rgb: 0xE2F3F7),
                                    primary: Color(rgb: 0x172B36), secondary: Color(rgb: 0x426170),
                                    action: Color(rgb: 0x00747D), accent: Color(rgb: 0xB23352))
}

@Observable
final class ThemeSelection {
    static let shared = ThemeSelection()
    private init() {}
    var current = Appearance(rawValue: UserDefaults.standard.string(forKey: "appTheme") ?? "") ?? .dark {
        didSet { UserDefaults.standard.set(current.rawValue, forKey: "appTheme") }
    }
}

enum VDTheme {
    static var current: Appearance { ThemeSelection.shared.current }
    static var scheme: ColorScheme { current == .dark ? .dark : .light }
    static var bg: Color { current.palette.bg }
    static var card: Color { current.palette.card }
    static var cardElevated: Color { current.palette.elevated }
    static var input: Color { current.palette.input }
    static var border: Color { (current.artwork == nil ? textPrimary : mint).opacity(scheme == .dark ? 0.08 : 0.19) }
    static var mint: Color { current.palette.action }
    static var mintSoft: Color { scheme == .dark ? Color(rgb: 0x133831) : mint.opacity(0.11) }
    static var mintBorder: Color { mint.opacity(0.4) }
    static var accent: Color { current.palette.accent }
    static var accentSoft: Color { scheme == .dark ? Color(rgb: 0x1B2E4A) : accent.opacity(0.11) }
    static var amber: Color { Color(rgb: scheme == .dark ? 0xFBBF24 : 0x925000) }
    static var amberSoft: Color { scheme == .dark ? Color(rgb: 0x3A2C17) : Color(rgb: 0xFFF0D5) }
    static var danger: Color { Color(rgb: scheme == .dark ? 0xF87171 : 0xB02040) }
    static var dangerSoft: Color { scheme == .dark ? Color(rgb: 0x3F1D23) : Color(rgb: 0xFFE6EB) }
    static var textPrimary: Color { current.palette.primary }
    static var textSecondary: Color { current.palette.secondary }
    static var onAction: Color { scheme == .dark ? .black : .white }
}

struct ThemeBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        VDTheme.bg.overlay {
            if let artwork = VDTheme.current.artwork, !opaque {
                GeometryReader { proxy in
                    let portrait = proxy.size.height > proxy.size.width
                    let isFestival = VDTheme.current == .hoshino
                    Image(artwork + (portrait ? "-portrait" : "-bg"))
                        .resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .overlay(LinearGradient(colors: [VDTheme.bg.opacity(isFestival ? 0.08 : 0.35),
                                                         VDTheme.bg.opacity(isFestival ? 0.28 : 0.8)],
                                                startPoint: .top, endPoint: .bottom))
                }
            }
        }.ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }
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
        .overlay(shape.strokeBorder(VDTheme.textPrimary.opacity(0.10), lineWidth: 1))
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
                .background(VDTheme.textPrimary.opacity(0.05), in: Capsule())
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

struct VDChatImagePreviewItem: Identifiable {
    let id = UUID()
    let url: String
    let image: UIImage?
}

struct VDChatImageView: View {
    let urlString: String
    let declaredWidth: Int64?
    let declaredHeight: Int64?
    var isSticker: Bool = false
    var onOpen: ((UIImage?) -> Void)? = nil

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String = ""
    @State private var failed = false
    @State private var retryNonce = 0

    private var displaySize: CGSize {
        let maxW: CGFloat = isSticker ? 128 : 240
        let maxH: CGFloat = isSticker ? 128 : 280
        let minSide: CGFloat = isSticker ? 64 : 88

        var rawW = CGFloat(declaredWidth ?? 0)
        var rawH = CGFloat(declaredHeight ?? 0)
        if let img = displayedImage, img.size.width > 0, img.size.height > 0 {
            rawW = img.size.width
            rawH = img.size.height
        }
        guard rawW > 0, rawH > 0 else {
            return CGSize(width: isSticker ? 108 : 180, height: isSticker ? 108 : 135)
        }
        let scale = min(maxW / rawW, maxH / rawH, 1.0)
        let w = max(minSide, min(maxW, (rawW * scale).rounded()))
        let h = max(minSide, min(maxH, (rawH * scale).rounded()))
        return CGSize(width: w, height: h)
    }

    private var canonicalKey: String {
        VDAvatarCache.canonicalKey(for: urlString)
    }

    private var displayedImage: UIImage? {
        let key = canonicalKey
        if !key.isEmpty, let cached = VDAvatarCache.shared.cachedImage(forKey: key) {
            return cached
        }
        if !key.isEmpty && loadedKey == key {
            return loadedImage
        }
        return nil
    }

    var body: some View {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = canonicalKey
        let img = displayedImage
        let sz = displaySize
        let loadToken = "\(img != nil ? key : trimmed)#\(retryNonce)"
        let radius: CGFloat = isSticker ? 8 : 12

        Group {
            if let img {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(width: sz.width, height: sz.height)
                    .background(isSticker ? Color.clear : VDTheme.input.opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(isSticker ? Color.clear : VDTheme.border, lineWidth: 0.8)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onOpen?(img)
                    }
            } else if failed {
                Button {
                    failed = false
                    retryNonce += 1
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.title3)
                            .foregroundStyle(VDTheme.textSecondary)
                        Text("图片加载失败 · 点击重试")
                            .font(.caption2)
                            .foregroundStyle(VDTheme.textSecondary)
                    }
                    .frame(width: sz.width, height: min(sz.height, 110))
                    .background(VDTheme.input, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(VDTheme.border, lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(VDTheme.input)
                    ProgressView()
                        .controlSize(.small)
                }
                .frame(width: sz.width, height: sz.height)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(VDTheme.border, lineWidth: 0.8)
                )
            }
        }
        .task(id: loadToken) {
            guard !trimmed.isEmpty, !key.isEmpty else {
                failed = true
                return
            }
            if let cached = VDAvatarCache.shared.cachedImage(forKey: key) {
                loadedImage = cached
                loadedKey = key
                failed = false
                return
            }
            if let fetched = await VDAvatarCache.shared.load(urlString: trimmed, canonicalKey: key) {
                loadedImage = fetched
                loadedKey = key
                failed = false
            } else {
                failed = true
            }
        }
    }
}

struct VDImagePreviewSheet: View {
    let item: VDChatImagePreviewItem
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let img = image ?? item.image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                scale = min(max(lastScale * value, 1.0), 4.0)
                            }
                            .onEnded { _ in
                                lastScale = scale
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if scale > 1.05 {
                                scale = 1.0
                                lastScale = 1.0
                            } else {
                                scale = 2.2
                                lastScale = 2.2
                            }
                        }
                    }
                    .padding(12)
            } else {
                ProgressView()
                    .tint(.white)
            }

            VStack {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(14)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
        }
        .task {
            if item.image == nil {
                let key = VDAvatarCache.canonicalKey(for: item.url)
                image = await VDAvatarCache.shared.load(urlString: item.url, canonicalKey: key)
            }
        }
    }
}
