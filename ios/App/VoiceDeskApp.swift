import SwiftUI
import AVKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Self.orientationMask = UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }

    @MainActor
    static func setOrientation(landscape: Bool, preferred: UIInterfaceOrientationMask? = nil) {
        guard UIDevice.current.userInterfaceIdiom != .pad else { return }
        let mask: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        let target: UIInterfaceOrientationMask = preferred ?? (landscape ? .landscapeRight : .portrait)
        orientationMask = mask
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                var vc = window.rootViewController
                while let current = vc {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = current.presentedViewController
                }
            }
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
        }
    }
}

@main
struct VoiceDeskApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = VoiceStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MainTabShell(store: store)
                .preferredColorScheme(.dark)
                .tint(VDTheme.mint)
                .task { await store.restoreLogin() }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    var tick = 0
                    while !Task.isCancelled {
                        await store.refreshRoster(includeRooms: tick % 3 == 0)
                        tick += 1
                        do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    }
                }
                .onChange(of: scenePhase == .active && store.media.selected != nil, initial: true) { _, watching in
                    UIApplication.shared.isIdleTimerDisabled = watching
                }
                .alert("VoiceDesk", isPresented: Binding(
                    get: { store.error != nil && !store.showVoiceStage },
                    set: { if !$0 { store.error = nil } }
                ), actions: { Button("好") { store.error = nil } },
                   message: { Text(store.error ?? "") })
                .alert("暂无缓存凭据（已拦截信令）", isPresented: Binding(
                    get: { store.pendingStealthJoin != nil },
                    set: { if !$0 { store.pendingStealthJoin = nil } }
                ), presenting: store.pendingStealthJoin, actions: { pending in
                    Button(pending.channel.count > 0 ? "仍然短暂取票并进入" : "短暂取票并隐身进入",
                           role: pending.channel.count > 0 ? .destructive : nil) {
                        Task { await store.confirmPendingStealthJoin() }
                    }
                    Button("取消", role: .cancel) { store.pendingStealthJoin = nil }
                }, message: { pending in
                    if pending.channel.count > 0 {
                        Text("「\(pending.channel.name)」暂无本机或远端缓存凭据，且当前有 \(pending.channel.count) 人！继续将会向黑盒发送一次 enter/exit（约 1 秒后退出名单），之后 11.5 小时零痕迹。")
                    } else {
                        Text("「\(pending.channel.name)」暂无本机或远端缓存凭据（当前无人）。点击继续会发送一次 enter/exit 获取 11.5 小时凭据，之后可完全零痕迹隐身进入。")
                    }
                })
                .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { _ in
                    Task { await store.leave() }
                }
        }
    }
}

private struct MainTabShell: View {
    @ObservedObject var store: VoiceStore
    @State private var selectedTab = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                RoomsTab(store: store, openSettings: { selectedTab = 2 })
                    .tabItem { Label("频道", systemImage: "waveform.circle.fill") }
                    .tag(0)

                CredentialsTab(store: store, openSettings: { selectedTab = 2 })
                    .tabItem { Label("凭据", systemImage: "key.horizontal.fill") }
                    .tag(1)

                SettingsTab(store: store)
                    .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
                    .tag(2)
            }
            .toolbarBackground(VDTheme.card, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)

            if store.phase != .idle && !store.showVoiceStage {
                FloatingVoiceBar(store: store)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 58)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if let notice = store.notice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(VDTheme.mint)
                    Text(notice)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(VDTheme.textPrimary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(VDTheme.cardElevated, in: Capsule())
                .overlay(Capsule().strokeBorder(VDTheme.mintBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .onTapGesture { store.notice = nil }
                .task(id: notice) {
                    try? await Task.sleep(for: .seconds(3.5))
                    if store.notice == notice { store.notice = nil }
                }
            }
        }
        .fullScreenCover(isPresented: $store.showVoiceStage) {
            VoiceStageView(store: store)
                .preferredColorScheme(.dark)
        }
    }
}

private struct FloatingVoiceBar: View {
    @ObservedObject var store: VoiceStore

    var body: some View {
        HStack(spacing: 12) {
            Button { store.showVoiceStage = true } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(VDTheme.mintSoft)
                            .frame(width: 36, height: 36)
                        Image(systemName: !store.signalingInChannel && store.invisible ? "eye.slash.fill" : "headphones")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(VDTheme.mint)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.channel?.name ?? "语音连接中")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(VDTheme.textPrimary)
                            .lineLimit(1)
                        Text("\(store.shortStealthBadge) · \(store.activeRoomName)")
                            .font(.caption)
                            .foregroundStyle(VDTheme.mint)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)

            if store.phase == .listening {
                Button { store.togglePlayback() } label: {
                    Image(systemName: store.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(store.muted ? VDTheme.amber : VDTheme.textPrimary)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
            }

            Button { Task { await store.leave() } } label: {
                Image(systemName: "phone.down.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(VDTheme.danger, in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(VDTheme.cardElevated.opacity(0.96), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(VDTheme.mintBorder.opacity(0.8), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }
}

private struct RoomsTab: View {
    @ObservedObject var store: VoiceStore
    let openSettings: () -> Void
    @State private var searchText = ""

    private var filteredRooms: [VoiceRoom] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.rooms }
        return store.rooms.filter { room in
            room.name.localizedCaseInsensitiveContains(q) ||
                room.room_id.contains(q) ||
                (room.members ?? []).contains { $0.displayName.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                VDTheme.bg.ignoresSafeArea()
                if !store.didLoadRooms {
                    WelcomeSignInView(store: store, openSettings: openSettings)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if !store.favorites.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("收藏频道")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(VDTheme.textSecondary)
                                        .padding(.horizontal, 4)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 12) {
                                            ForEach(store.favorites) { fav in
                                                if let room = store.rooms.first(where: { $0.id == fav.roomID }) {
                                                    FavoriteCard(store: store, favorite: fav, room: room)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("我的房间 · \(filteredRooms.count)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(VDTheme.textSecondary)
                                    Spacer()
                                    if store.loading {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                                .padding(.horizontal, 4)

                                if filteredRooms.isEmpty {
                                    VDCard {
                                        Text(searchText.isEmpty ? "账号中暂无房间" : "没有匹配的房间")
                                            .font(.subheadline)
                                            .foregroundStyle(VDTheme.textSecondary)
                                            .frame(maxWidth: .infinity, alignment: .center)
                                            .padding(.vertical, 16)
                                    }
                                } else {
                                    LazyVStack(spacing: 10) {
                                        ForEach(filteredRooms) { room in
                                            NavigationLink(value: room.id) {
                                                RoomRowCard(room: room)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, store.phase != .idle ? 84 : 24)
                    }
                    .refreshable {
                        await store.discover()
                    }
                    .searchable(text: $searchText, prompt: "搜索房间或成员")
                }
            }
            .navigationTitle("VoiceDesk")
            .navigationDestination(for: String.self) { roomID in
                if let room = store.rooms.first(where: { $0.id == roomID }) {
                    RoomDetailView(store: store, initialRoom: room)
                }
            }
            .toolbar {
                if store.didLoadRooms {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            store.joinInvisible.toggle()
                        } label: {
                            VDPill(
                                text: store.joinInvisible ? "完全隐身" : "普通模式",
                                icon: store.joinInvisible ? "eye.slash.fill" : "person.wave.2.fill",
                                fg: store.joinInvisible ? VDTheme.mint : VDTheme.accent,
                                bg: store.joinInvisible ? VDTheme.mintSoft : VDTheme.accentSoft,
                                border: store.joinInvisible ? VDTheme.mintBorder : VDTheme.accent.opacity(0.4)
                            )
                        }
                        .disabled(store.phase != .idle)
                    }
                }
            }
        }
    }
}

private struct WelcomeSignInView: View {
    @ObservedObject var store: VoiceStore
    let openSettings: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: [VDTheme.mintSoft, VDTheme.accentSoft], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 72, height: 72)
                        Image(systemName: "waveform.and.magnifyingglass")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(VDTheme.mint)
                    }
                    Text("VoiceDesk")
                        .font(.title.bold())
                        .foregroundStyle(VDTheme.textPrimary)
                    Text("低打扰隐身收听与屏幕共享客户端")
                        .font(.subheadline)
                        .foregroundStyle(VDTheme.textSecondary)
                }
                .padding(.top, 28)

                VDCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("黑盒账号 Cookie")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(VDTheme.textPrimary)

                        SecureField("粘贴包含 user_heybox_id 的 Cookie", text: $store.cookie)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .padding(12)
                            .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

                        Toggle("用本机钥匙串记住登录", isOn: $store.remember)
                            .font(.subheadline)

                        Button {
                            Task { await store.discover() }
                        } label: {
                            HStack {
                                if store.loading {
                                    ProgressView().tint(.black)
                                } else {
                                    Image(systemName: "arrow.right.circle.fill")
                                }
                                Text(store.loading ? "正在加载房间..." : "加载我的房间")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .foregroundStyle(.black)
                            .background(VDTheme.mint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(store.cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.loading)
                        .opacity(store.cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                    }
                }

                Button(action: openSettings) {
                    HStack(spacing: 8) {
                        Image(systemName: "server.rack")
                        Text(store.hasRemoteConfigured ? "远端凭据服务已配置 · 前往管理" : "配置远端凭据服务（可选）")
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(VDTheme.textSecondary)
                }
            }
            .padding(20)
        }
    }
}

private struct FavoriteCard: View {
    @ObservedObject var store: VoiceStore
    let favorite: VoiceStore.Favorite
    let room: VoiceRoom

    var body: some View {
        let badge = store.cacheBadge(roomID: favorite.roomID, channelID: favorite.channelID)
        Button {
            Task { await store.openFavorite(favorite) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(VDTheme.amber)
                    Text(favorite.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(VDTheme.textPrimary)
                        .lineLimit(1)
                }
                Text(room.name)
                    .font(.caption)
                    .foregroundStyle(VDTheme.textSecondary)
                    .lineLimit(1)
                if let badge {
                    VDPill(text: "\(badge.sourceLabel) · \(TicketResolver.formatRemaining(badge.remainingSeconds))",
                           icon: "checkmark.shield.fill")
                } else {
                    VDPill(text: "无缓存", icon: "shield", fg: VDTheme.textSecondary,
                           bg: Color.white.opacity(0.05), border: VDTheme.border)
                }
            }
            .padding(12)
            .frame(width: 170, alignment: .leading)
            .background(VDTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VDTheme.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(store.loading || store.phase != .idle)
    }
}

private struct RoomRowCard: View {
    let room: VoiceRoom

    var body: some View {
        let members = room.members ?? []
        let hasSharer = members.contains { $0.sharing }
        VDCard(padding: 13) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VDAvatar(address: room.avatar, name: room.name, size: 44, cornerRadius: 13)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(room.name)
                                .font(.headline)
                                .foregroundStyle(VDTheme.textPrimary)
                                .lineLimit(1)
                            if hasSharer {
                                Image(systemName: "rectangle.inset.filled.and.person.filled")
                                    .font(.caption)
                                    .foregroundStyle(VDTheme.accent)
                            }
                        }
                        if !members.isEmpty {
                            Text(members.map(\.displayName).joined(separator: "、"))
                                .font(.caption)
                                .foregroundStyle(VDTheme.textSecondary)
                                .lineLimit(1)
                        } else {
                            Text("点击查看语音频道")
                                .font(.caption)
                                .foregroundStyle(VDTheme.textSecondary.opacity(0.75))
                        }
                    }
                    Spacer()
                    if let count = room.count {
                        VDOccupancyPill(count: count)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VDTheme.textSecondary.opacity(0.6))
                }
                if !members.isEmpty {
                    HStack(spacing: 8) {
                        VDAvatarStack(members: members)
                        if hasSharer {
                            VDPill(text: "有人共享屏幕", icon: "play.tv.fill",
                                   fg: VDTheme.accent, bg: VDTheme.accentSoft, border: VDTheme.accent.opacity(0.35))
                        }
                        Spacer()
                    }
                }
            }
        }
    }
}

private struct RoomDetailView: View {
    @ObservedObject var store: VoiceStore
    let initialRoom: VoiceRoom

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                StealthPolicyCard(store: store)

                if store.rosterStale {
                    VDCard(padding: 10, background: VDTheme.amberSoft, border: VDTheme.amber.opacity(0.3)) {
                        Label("上次刷新失败，当前显示缓存名单", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(VDTheme.amber)
                    }
                }

                if store.loading && store.channels.isEmpty {
                    ProgressView("正在读取语音频道...")
                        .padding(.top, 40)
                } else if store.channels.isEmpty {
                    VDCard {
                        Text("该房间暂无语音频道")
                            .font(.subheadline)
                            .foregroundStyle(VDTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 20)
                    }
                } else {
                    ForEach(store.channels) { channel in
                        ChannelCard(store: store, room: initialRoom, channel: channel)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, store.phase != .idle ? 84 : 24)
        }
        .background(VDTheme.bg.ignoresSafeArea())
        .navigationTitle(initialRoom.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await store.open(initialRoom)
        }
        .task(id: initialRoom.id) {
            if store.room?.id != initialRoom.id || store.channels.isEmpty {
                await store.open(initialRoom)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if store.phase == .idle &&
                    store.channels.contains(where: { $0.count == 0 && !store.hasCachedCredential(roomID: initialRoom.id, channelID: $0.id) }) {
                    Button {
                        Task { await store.prefetchEmptyChannels() }
                    } label: {
                        Image(systemName: "key.fill")
                    }
                    .accessibilityLabel("预取全部无人频道")
                    .disabled(store.loading || store.prefetchingChannelID != nil)
                }
                Button {
                    Task { await store.open(initialRoom) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.loading)
            }
        }
    }
}

private struct StealthPolicyCard: View {
    @ObservedObject var store: VoiceStore

    var body: some View {
        VDCard(padding: 14,
               background: store.joinInvisible ? VDTheme.card : VDTheme.card,
               border: store.joinInvisible ? VDTheme.mintBorder.opacity(0.7) : VDTheme.border) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 8) {
                        Image(systemName: store.joinInvisible ? "eye.slash.fill" : "person.wave.2.fill")
                            .foregroundStyle(store.joinInvisible ? VDTheme.mint : VDTheme.accent)
                        Text(store.joinInvisible ? "完全隐身模式" : "普通可见模式")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(VDTheme.textPrimary)
                    }
                    Spacer()
                    Toggle("", isOn: $store.joinInvisible)
                        .labelsHidden()
                        .disabled(store.phase != .idle)
                }
                if store.joinInvisible {
                    Divider().overlay(VDTheme.border)
                    Toggle(isOn: $store.strictStealth) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("严格零信令保护")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.textPrimary)
                            Text("命中本机/远端缓存时 0 信令直连 RTC；无缓存时绝不自动发 enter/exit")
                                .font(.caption2)
                                .foregroundStyle(VDTheme.textSecondary)
                        }
                    }
                    .disabled(store.phase != .idle)
                } else {
                    Text("将保持黑盒语音频道在线，黑盒成员名单与 RTC 均可见。")
                        .font(.caption)
                        .foregroundStyle(VDTheme.textSecondary)
                }
            }
        }
    }
}

private struct ChannelCard: View {
    @ObservedObject var store: VoiceStore
    let room: VoiceRoom
    let channel: VoiceChannel

    var body: some View {
        let badge = store.cacheBadge(roomID: room.id, channelID: channel.id)
        let scheduled = store.isRemoteScheduled(roomID: room.id, channelID: channel.id)
        let savedFav = store.favorites.contains { $0.channelID == channel.id && $0.roomID == room.id }
        let isCurrentActive = store.phase != .idle && store.channel?.id == channel.id
        let isResolving = store.resolvingChannelID == channel.id

        VDCard(padding: 14,
               background: isCurrentActive ? VDTheme.cardElevated : VDTheme.card,
               border: isCurrentActive ? VDTheme.mintBorder : VDTheme.border) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text(channel.name)
                        .font(.headline)
                        .foregroundStyle(VDTheme.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    VDOccupancyPill(count: channel.count)
                    Button {
                        store.toggleFavorite(channel)
                    } label: {
                        Image(systemName: savedFav ? "star.fill" : "star")
                            .font(.subheadline)
                            .foregroundStyle(savedFav ? VDTheme.amber : VDTheme.textSecondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                }

                // Credential badge strip
                HStack(spacing: 6) {
                    if let badge {
                        VDPill(
                            text: "\(badge.sourceLabel)缓存 · 零痕迹直连 · 剩 \(TicketResolver.formatRemaining(badge.remainingSeconds))",
                            icon: "checkmark.shield.fill"
                        )
                    } else if channel.count == 0 {
                        VDPill(
                            text: "当前无人 · 可安全预取凭据",
                            icon: "shield",
                            fg: VDTheme.textSecondary,
                            bg: Color.white.opacity(0.05),
                            border: VDTheme.border
                        )
                    } else if store.joinInvisible {
                        VDPill(
                            text: "暂无缓存 · 严格模式已拦截信令",
                            icon: "exclamationmark.shield.fill",
                            fg: VDTheme.amber,
                            bg: VDTheme.amberSoft,
                            border: VDTheme.amber.opacity(0.35)
                        )
                    }
                    Spacer(minLength: 0)
                }

                // Members inside channel
                if let members = channel.members, !members.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(members, id: \.user_id) { member in
                            HStack(spacing: 10) {
                                VDAvatar(address: member.avatar, name: member.displayName, size: 30)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(member.displayName)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(VDTheme.textPrimary)
                                        .lineLimit(1)
                                    if member.sharing {
                                        Text("正在共享屏幕")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(VDTheme.accent)
                                    }
                                }
                                Spacer()
                                if member.sharing {
                                    Button {
                                        if isCurrentActive {
                                            store.showVoiceStage = true
                                        } else {
                                            Task { await store.join(channel, watching: member.user_id) }
                                        }
                                    } label: {
                                        Label(store.joinInvisible ? "隐身观看" : "观看", systemImage: "play.tv.fill")
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .foregroundStyle(.white)
                                            .background(VDTheme.accent, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!isCurrentActive && (store.phase != .idle || store.resolvingChannelID != nil))
                                }
                            }
                        }
                    }
                    .padding(10)
                    .background(VDTheme.input.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if channel.count > 0 {
                    Text("频道内有 \(channel.count) 人（平台未返回昵称）")
                        .font(.caption)
                        .foregroundStyle(VDTheme.textSecondary)
                }

                // Action Row
                HStack(spacing: 8) {
                    Button {
                        if isCurrentActive {
                            store.showVoiceStage = true
                        } else {
                            Task { await store.join(channel) }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if isResolving {
                                ProgressView().controlSize(.small).tint(.black)
                            } else {
                                Image(systemName: isCurrentActive ? "waveform" : (store.joinInvisible ? "eye.slash.fill" : "headphones"))
                                    .font(.subheadline.weight(.semibold))
                            }
                            Text(isCurrentActive ? "返回通话界面" : (isResolving ? "检查缓存..." : (store.joinInvisible ? "隐身收听" : "加入收听")))
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(isCurrentActive || store.joinInvisible ? Color.black : Color.white)
                        .background(
                            isCurrentActive || store.joinInvisible ? VDTheme.mint : VDTheme.accent,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!isCurrentActive && (store.phase != .idle || store.resolvingChannelID != nil))
                    .opacity(!isCurrentActive && store.phase != .idle ? 0.4 : 1)

                    if channel.count == 0 && badge == nil && store.phase == .idle {
                        Button {
                            Task { await store.prefetchCredential(for: channel) }
                        } label: {
                            Group {
                                if store.prefetchingChannelID == channel.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "key.fill")
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(VDTheme.mint)
                            .frame(width: 42, height: 40)
                            .background(VDTheme.mintSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.mintBorder))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("预取凭据")
                        .disabled(store.prefetchingChannelID != nil)
                    }

                    if store.hasRemoteConfigured {
                        Button {
                            Task { await store.toggleRemoteSchedule(room: room, channel: channel) }
                        } label: {
                            Image(systemName: scheduled ? "clock.badge.checkmark.fill" : "clock")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(scheduled ? VDTheme.mint : VDTheme.textSecondary)
                                .frame(width: 42, height: 40)
                                .background(
                                    scheduled ? VDTheme.mintSoft : Color.white.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(scheduled ? VDTheme.mintBorder : VDTheme.border)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(scheduled ? "已加入远端定时刷新" : "加入远端定时刷新")
                        .disabled(store.remoteBusy || store.currentUserID.isEmpty)
                    }
                }
            }
        }
    }
}

private struct CredentialsTab: View {
    @ObservedObject var store: VoiceStore
    let openSettings: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Hero summary card
                    VDCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("凭据与远端状态")
                                        .font(.headline)
                                        .foregroundStyle(VDTheme.textPrimary)
                                    Text(store.currentUserID.isEmpty ? "请先在设置中填写账号 Cookie" : "当前账号 · UID \(store.currentUserID)")
                                        .font(.caption)
                                        .foregroundStyle(VDTheme.textSecondary)
                                }
                                Spacer()
                                if store.remoteBusy {
                                    ProgressView().controlSize(.small)
                                }
                            }

                            HStack(spacing: 10) {
                                StatTile(title: "本机缓存", value: "\(store.localTickets.count)", subtitle: "11.5h 有效", accent: VDTheme.mint)
                                StatTile(
                                    title: "远端服务",
                                    value: remoteValueText,
                                    subtitle: remoteSubtitleText,
                                    accent: store.remoteStatus != nil ? VDTheme.mint : (store.remoteError != nil ? VDTheme.danger : VDTheme.textSecondary)
                                )
                            }

                            if let err = store.remoteError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(VDTheme.danger)
                            }

                            if store.hasRemoteConfigured {
                                HStack(spacing: 8) {
                                    ActionChip(title: "刷新状态", icon: "arrow.clockwise", tint: VDTheme.textPrimary) {
                                        Task { await store.refreshRemoteStatus() }
                                    }
                                    ActionChip(title: "同步 Cookie", icon: "arrow.up.circle", tint: VDTheme.accent) {
                                        Task { await store.syncCookieToRemote() }
                                    }
                                    ActionChip(title: "无人检测", icon: "bolt.shield", tint: VDTheme.mint) {
                                        Task { await store.triggerRemoteRefresh() }
                                    }
                                }
                                .disabled(store.remoteBusy || store.currentUserID.isEmpty)
                            } else {
                                Button(action: openSettings) {
                                    Label("前往设置配置远端 Token 服务", systemImage: "gearshape.fill")
                                        .font(.subheadline.weight(.medium))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .foregroundStyle(VDTheme.accent)
                                        .background(VDTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // Remote schedules
                    if let schedules = store.remoteStatus?.schedules, !schedules.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("定时刷新 · UID \(store.currentUserID) · \(schedules.count) 个频道")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.textSecondary)
                                .padding(.horizontal, 4)

                            ForEach(schedules) { item in
                                let title = (item.label ?? "").isEmpty ? "\(store.roomName(for: item.room_id)) · 频道 \(item.channel_id)" : (item.label ?? "")
                                VDCard(padding: 13) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack {
                                            Text(title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(VDTheme.textPrimary)
                                                .lineLimit(1)
                                            Spacer()
                                            ScheduleStatusPill(status: item.status)
                                        }
                                        HStack {
                                            Text(item.message)
                                                .font(.caption)
                                                .foregroundStyle(VDTheme.textSecondary)
                                            Spacer()
                                            if let rem = item.remaining_seconds, rem > 0 {
                                                Text("剩 \(TicketResolver.formatRemaining(rem))")
                                                    .font(.caption.weight(.medium).monospacedDigit())
                                                    .foregroundStyle(VDTheme.mint)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Local cached tickets
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("本机钥匙串缓存 · \(store.localTickets.count)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.textSecondary)
                            Spacer()
                            if !store.localTickets.isEmpty {
                                Button("全部清空") { store.clearLocalTickets() }
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(VDTheme.danger)
                            }
                        }
                        .padding(.horizontal, 4)

                        if store.localTickets.isEmpty {
                            VDCard {
                                Text("暂无本机缓存凭据。可在无人频道点「预取」或由远端服务自动下发。")
                                    .font(.subheadline)
                                    .foregroundStyle(VDTheme.textSecondary)
                            }
                        } else {
                            ForEach(store.localTickets) { ticket in
                                VDCard(padding: 13) {
                                    HStack(spacing: 10) {
                                        Image(systemName: "checkmark.shield.fill")
                                            .foregroundStyle(VDTheme.mint)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(store.roomName(for: ticket.room_id))
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(VDTheme.textPrimary)
                                            Text("频道 \(ticket.channel_id)")
                                                .font(.caption)
                                                .foregroundStyle(VDTheme.textSecondary)
                                        }
                                        Spacer()
                                        Text("剩 \(TicketResolver.formatRemaining(ticket.remainingSeconds))")
                                            .font(.caption.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(VDTheme.mint)
                                        Button {
                                            store.removeLocalTicket(ticket)
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.caption)
                                                .foregroundStyle(VDTheme.textSecondary)
                                                .padding(6)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, store.phase != .idle ? 84 : 24)
            }
            .background(VDTheme.bg.ignoresSafeArea())
            .navigationTitle("隐身凭据")
            .refreshable {
                await store.refreshRemoteStatus()
            }
            .task {
                await store.refreshRemoteStatus()
            }
        }
    }

    private var remoteValueText: String {
        if !store.hasRemoteConfigured { return "未配置" }
        if store.currentUserID.isEmpty { return "未登录" }
        if let status = store.remoteStatus {
            let valid = status.credentials?.filter { $0.valid }.count ?? 0
            return "在线 · \(valid)"
        }
        return store.remoteError != nil ? "离线" : "待检测"
    }

    private var remoteSubtitleText: String {
        guard !store.currentUserID.isEmpty else { return "请先填写账号" }
        guard let status = store.remoteStatus else {
            return store.hasRemoteConfigured ? "下拉刷新检测" : "可自动无人续期"
        }
        let cookieState = status.cookie_saved ? "Cookie 已同步" : "未同步 Cookie"
        return cookieState
    }
}

private struct StatTile: View {
    let title: String
    let value: String
    let subtitle: String
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(VDTheme.textSecondary)
            Text(value)
                .font(.title3.bold().monospacedDigit())
                .foregroundStyle(accent)
                .lineLimit(1)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(VDTheme.textSecondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
    }
}

private struct ActionChip: View {
    let title: String
    let icon: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption.weight(.semibold))
                Text(title).font(.caption.weight(.semibold)).lineLimit(1)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VDTheme.border))
        }
        .buttonStyle(.plain)
    }
}

private struct ScheduleStatusPill: View {
    let status: String

    var body: some View {
        switch status {
        case "valid":
            VDPill(text: "有效", fg: VDTheme.mint, bg: VDTheme.mintSoft, border: VDTheme.mintBorder)
        case "deferred_occupied":
            VDPill(text: "有人推迟", fg: VDTheme.amber, bg: VDTheme.amberSoft, border: VDTheme.amber.opacity(0.35))
        case "error", "no_cookie":
            VDPill(text: status == "no_cookie" ? "缺 Cookie" : "异常", fg: VDTheme.danger, bg: VDTheme.dangerSoft, border: VDTheme.danger.opacity(0.35))
        default:
            VDPill(text: "待检测", fg: VDTheme.textSecondary, bg: Color.white.opacity(0.06), border: VDTheme.border)
        }
    }
}

private struct SettingsTab: View {
    @ObservedObject var store: VoiceStore

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VDCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Label("账号与登录", systemImage: "person.crop.circle.fill")
                                    .font(.headline)
                                    .foregroundStyle(VDTheme.textPrimary)
                                Spacer()
                                if !store.currentUserID.isEmpty {
                                    VDPill(text: "ID \(store.currentUserID)", fg: VDTheme.accent, bg: VDTheme.accentSoft, border: VDTheme.accent.opacity(0.35))
                                }
                            }
                            SecureField("黑盒账号 Cookie", text: $store.cookie)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .padding(12)
                                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                                .disabled(store.phase != .idle || store.loading || store.resolvingChannelID != nil || store.prefetchingChannelID != nil)

                            Toggle("用本机钥匙串记住登录", isOn: $store.remember)
                                .font(.subheadline)
                                .disabled(store.loading || store.phase != .idle)

                            Button {
                                Task { await store.discover() }
                            } label: {
                                Label(store.loading ? "加载中..." : "重新加载房间列表", systemImage: "arrow.clockwise")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .foregroundStyle(.black)
                                    .background(VDTheme.mint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(store.cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.loading || store.phase != .idle)
                        }
                    }

                    VDCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("隐身策略", systemImage: "eye.slash.fill")
                                .font(.headline)
                                .foregroundStyle(VDTheme.mint)

                            Toggle("默认完全隐身进入", isOn: $store.joinInvisible)
                                .font(.subheadline)
                                .disabled(store.phase != .idle)

                            Toggle(isOn: $store.strictStealth) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("严格零信令保护")
                                        .font(.subheadline)
                                    Text("无本机/远端缓存时拦截入房并弹窗确认，绝不私自向黑盒发送 enter/exit。")
                                        .font(.caption)
                                        .foregroundStyle(VDTheme.textSecondary)
                                }
                            }
                            .disabled(store.phase != .idle)
                        }
                    }

                    AudioProcessingCard(store: store, showLiveMeter: false)

                    VDCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("远端 Token 服务", systemImage: "server.rack")
                                .font(.headline)
                                .foregroundStyle(VDTheme.accent)

                            Text(store.currentUserID.isEmpty ? "请先填写含 user_heybox_id 的 Cookie" : "同步到 UID \(store.currentUserID) · 同账号更新 Cookie，新账号独立保存")
                                .font(.caption)
                                .foregroundStyle(VDTheme.textSecondary)

                            TextField("服务器地址或 IP:端口", text: $store.remoteURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(12)
                                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

                            SecureField("API Key（与 --api-key 一致）", text: $store.apiKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(12)
                                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

                            HStack(spacing: 8) {
                                ActionChip(title: "测试连接", icon: "checkmark.circle", tint: VDTheme.mint) {
                                    Task {
                                        await store.refreshRemoteStatus()
                                        if store.remoteStatus != nil { store.notice = "远端凭据服务连接正常" }
                                    }
                                }
                                ActionChip(title: "同步 Cookie", icon: "arrow.up.circle", tint: VDTheme.accent) {
                                    Task { await store.syncCookieToRemote() }
                                }
                            }
                            .disabled(store.remoteBusy || !store.hasRemoteConfigured || store.currentUserID.isEmpty)
                        }
                    }

                    VDCard(padding: 14) {
                        HStack {
                            Text("VoiceDesk iOS")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(VDTheme.textPrimary)
                            Spacer()
                            Text("v0.4.0")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VDTheme.textSecondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, store.phase != .idle ? 84 : 24)
            }
            .background(VDTheme.bg.ignoresSafeArea())
            .navigationTitle("设置")
        }
    }
}

private struct AudioOutputPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = UIColor(VDTheme.mint)
        return picker
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

private struct VoiceStageView: View {
    @ObservedObject var store: VoiceStore

    @State private var expanded = false
    @State private var landscapeFullscreen = true
    @State private var controlsVisible = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var confirmMic = false
    @State private var waitExpired = false

    var body: some View {
        ZStack {
            if expanded && store.phase == .listening && store.media.selected != nil {
                fullscreenViewer
            } else {
                standardStage
            }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(expanded)
        .persistentSystemOverlays(expanded ? .hidden : .automatic)
        .alert("VoiceDesk", isPresented: Binding(
            get: { store.error != nil && store.showVoiceStage },
            set: { if !$0 { store.error = nil } }
        ), actions: { Button("好") { store.error = nil } },
           message: { Text(store.error ?? "") })
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            guard store.phase == .listening, store.media.selected != nil, !expanded else { return }
            switch UIDevice.current.orientation {
            case .landscapeLeft:
                enterFullscreen(preferred: .landscapeRight)
            case .landscapeRight:
                enterFullscreen(preferred: .landscapeLeft)
            default:
                break
            }
        }
        .onChange(of: store.media.selected) { _, stream in
            if stream == nil && expanded { exitFullscreen() }
        }
        .onChange(of: store.phase) { _, phase in
            if phase != .listening && expanded { exitFullscreen() }
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            if expanded {
                expanded = false
            }
            AppDelegate.setOrientation(landscape: false)
        }
    }

    private func enterFullscreen(preferred: UIInterfaceOrientationMask = .landscapeRight) {
        guard store.media.selected != nil else { return }
        landscapeFullscreen = true
        controlsVisible = true
        expanded = true
        AppDelegate.setOrientation(landscape: true, preferred: preferred)
        scheduleAutoHideControls()
    }

    private func exitFullscreen() {
        hideControlsTask?.cancel()
        hideControlsTask = nil
        controlsVisible = true
        expanded = false
        AppDelegate.setOrientation(landscape: false, preferred: .portrait)
    }

    private func toggleFullscreenOrientation() {
        landscapeFullscreen.toggle()
        AppDelegate.setOrientation(landscape: landscapeFullscreen)
        scheduleAutoHideControls()
    }

    private func toggleFullscreenControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            controlsVisible.toggle()
        }
        if controlsVisible {
            scheduleAutoHideControls()
        } else {
            hideControlsTask?.cancel()
            hideControlsTask = nil
        }
    }

    private func scheduleAutoHideControls() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard expanded, controlsVisible, !confirmMic else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                controlsVisible = false
            }
        }
    }

    private var fullscreenViewer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(store: store) { toggleFullscreenControls() }
                .ignoresSafeArea()

            if controlsVisible {
                VStack(spacing: 0) {
                    // Top translucent bar
                    HStack(spacing: 10) {
                        Button { exitFullscreen() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.backward")
                                    .font(.subheadline.weight(.bold))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(store.media.selected.map { store.label(for: $0) } ?? "屏幕共享")
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(store.channel?.name ?? "") · \(store.shortStealthBadge)")
                                        .font(.caption2)
                                        .foregroundStyle(VDTheme.mint)
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            store.media.setFillScreen(!store.media.fillScreen)
                            scheduleAutoHideControls()
                        } label: {
                            Label(store.media.fillScreen ? "铺满" : "适应",
                                  systemImage: store.media.fillScreen ? "rectangle.arrowtriangle.2.inward" : "aspectratio")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        if UIDevice.current.userInterfaceIdiom != .pad {
                            Button { toggleFullscreenOrientation() } label: {
                                Image(systemName: "rotate.right")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("切换横竖屏")
                        }

                        if AVPictureInPictureController.isPictureInPictureSupported() {
                            Button {
                                store.picture.toggle()
                                scheduleAutoHideControls()
                            } label: {
                                Image(systemName: "pip")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("画中画")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                    .background(
                        LinearGradient(colors: [Color.black.opacity(0.72), Color.clear],
                                       startPoint: .top, endPoint: .bottom)
                            .ignoresSafeArea(edges: .top)
                    )

                    Spacer()

                    // Bottom controls + optional multi-sharer switcher
                    VStack(spacing: 10) {
                        if store.media.screens.count > 1 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(store.media.screens.keys.sorted(), id: \.self) { id in
                                        let active = store.media.selected == id
                                        Button {
                                            store.selectScreen(id)
                                            scheduleAutoHideControls()
                                        } label: {
                                            Text(store.label(for: id))
                                                .font(.caption.weight(.semibold))
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .foregroundStyle(active ? Color.black : Color.white)
                                                .background(active ? VDTheme.mint : Color.white.opacity(0.16), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }

                        HStack(spacing: 14) {
                            micButton
                            if store.media.voiceMode == .pushToTalk && store.mic {
                                pttHoldPill
                            }
                            muteButton
                            Button {
                                store.media.sharedSound.toggle()
                                store.media.syncAudio()
                                store.objectWillChange.send()
                                scheduleAutoHideControls()
                            } label: {
                                Image(systemName: store.media.sharedSound ? "hifispeaker.fill" : "hifispeaker")
                                    .font(.title3)
                                    .foregroundStyle(store.media.sharedSound ? VDTheme.mint : VDTheme.textSecondary)
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("共享声音")

                            Button {
                                if let current = store.media.selected {
                                    store.selectScreen(current)
                                }
                                scheduleAutoHideControls()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("重连画面")

                            Button { exitFullscreen() } label: {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("退出全屏")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.bottom, 12)
                    .padding(.top, 18)
                    .frame(maxWidth: .infinity)
                    .background(
                        LinearGradient(colors: [Color.clear, Color.black.opacity(0.72)],
                                       startPoint: .top, endPoint: .bottom)
                            .ignoresSafeArea(edges: .bottom)
                    )
                }
                .transition(.opacity)
            }
        }
    }

    private var standardStage: some View {
        NavigationStack {
            ZStack {
                VDTheme.bg.ignoresSafeArea()
                if store.phase == .listening {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            // Status Banner Card
                            VDCard(padding: 14,
                                   background: !store.signalingInChannel && store.invisible ? VDTheme.mintSoft.opacity(0.6) : VDTheme.card,
                                   border: !store.signalingInChannel && store.invisible ? VDTheme.mintBorder : VDTheme.border) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Label(store.visibilitySummary,
                                              systemImage: !store.signalingInChannel && store.invisible ? "eye.slash.fill" : "person.wave.2.fill")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(!store.signalingInChannel && store.invisible ? VDTheme.mint : VDTheme.textPrimary)
                                        Spacer()
                                        AudioOutputPicker()
                                            .frame(width: 36, height: 36)
                                            .accessibilityLabel("音频输出")
                                    }
                                    if let source = store.tokenSource {
                                        let expiry = store.credentialRemainingText.map { " · 剩余 \($0)" } ?? ""
                                        Text("凭据来源：\(source)\(expiry)")
                                            .font(.caption)
                                            .foregroundStyle(VDTheme.textSecondary)
                                    }
                                }
                            }

                            // Screen share theater
                            VDCard(padding: 14) {
                                VStack(alignment: .leading, spacing: 12) {
                                    HStack {
                                        Label("屏幕共享", systemImage: "play.tv.fill")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(VDTheme.textPrimary)
                                        Spacer()
                                        if store.media.selected != nil {
                                            if AVPictureInPictureController.isPictureInPictureSupported() {
                                                Button { store.picture.toggle() } label: {
                                                    Image(systemName: "pip")
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundStyle(VDTheme.textPrimary)
                                                        .frame(width: 32, height: 32)
                                                        .background(Color.white.opacity(0.08), in: Circle())
                                                }
                                                .buttonStyle(.plain)
                                            }
                                            Button { enterFullscreen() } label: {
                                                Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.black)
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .background(VDTheme.mint, in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }

                                    if let selected = store.media.selected {
                                        ZStack(alignment: .bottomTrailing) {
                                            VideoSurface(store: store) { enterFullscreen() }
                                                .aspectRatio(16 / 9, contentMode: .fit)
                                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

                                            Button { enterFullscreen() } label: {
                                                Label("横屏全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .background(.ultraThinMaterial, in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                            .padding(10)
                                        }

                                        HStack {
                                            Toggle("共享声音", isOn: sharedSound)
                                                .font(.subheadline)
                                            Spacer()
                                            Button("重连画面") {
                                                store.selectScreen(selected)
                                            }
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(VDTheme.accent)
                                        }
                                    }

                                    if let publisher = store.requestedPublisher {
                                        HStack(spacing: 10) {
                                            if waitExpired {
                                                Image(systemName: "exclamationmark.circle")
                                                    .foregroundStyle(VDTheme.amber)
                                                Text("尚未收到共享，请确认对方仍在共享")
                                                    .font(.caption)
                                            } else {
                                                ProgressView().controlSize(.small)
                                                Text("正在等待共享画面...")
                                                    .font(.caption)
                                                    .foregroundStyle(VDTheme.textSecondary)
                                            }
                                            Spacer()
                                            Button("取消") { store.selectScreen(nil) }
                                                .font(.caption.weight(.semibold))
                                        }
                                        .task(id: publisher) {
                                            waitExpired = false
                                            do { try await Task.sleep(for: .seconds(15)) } catch { return }
                                            waitExpired = true
                                        }
                                    }

                                    if store.media.screens.isEmpty && store.requestedPublisher == nil {
                                        Text("频道内暂无屏幕共享")
                                            .font(.caption)
                                            .foregroundStyle(VDTheme.textSecondary)
                                    } else if !store.media.screens.isEmpty {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: 8) {
                                                ForEach(store.media.screens.keys.sorted(), id: \.self) { id in
                                                    let active = store.media.selected == id
                                                    Button {
                                                        store.selectScreen(active ? nil : id)
                                                    } label: {
                                                        Label(
                                                            (active ? "正在看 · " : "观看 · ") + store.label(for: id),
                                                            systemImage: active ? "stop.circle.fill" : "play.circle.fill"
                                                        )
                                                        .font(.caption.weight(.semibold))
                                                        .padding(.horizontal, 12)
                                                        .padding(.vertical, 8)
                                                        .foregroundStyle(active ? Color.black : VDTheme.textPrimary)
                                                        .background(
                                                            active ? VDTheme.mint : Color.white.opacity(0.08),
                                                            in: Capsule()
                                                        )
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            // Audio mixer card
                            VDCard(padding: 14) {
                                VStack(alignment: .leading, spacing: 12) {
                                    Label("混音播放音量", systemImage: "speaker.wave.2.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(VDTheme.textPrimary)
                                    volumeSlider(screen: false)
                                    volumeSlider(screen: true)
                                }
                            }

                            // Mic, ANS noise suppression & voice gate card
                            AudioProcessingCard(store: store, showLiveMeter: true)

                            // Channel Roster
                            if let channel = store.channel {
                                VDCard(padding: 14) {
                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Label("频道成员", systemImage: "person.2.fill")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(VDTheme.textPrimary)
                                            Spacer()
                                            VDOccupancyPill(count: channel.count)
                                        }
                                        if store.rosterStale {
                                            Text("上次刷新失败")
                                                .font(.caption)
                                                .foregroundStyle(VDTheme.amber)
                                        }
                                        let members = channel.members ?? []
                                        if members.isEmpty {
                                            Text(channel.count == 0 ? "当前无人（你自己已隐身）" : "暂无成员昵称数据")
                                                .font(.caption)
                                                .foregroundStyle(VDTheme.textSecondary)
                                        } else {
                                            ForEach(members, id: \.user_id) { member in
                                                let speaking = store.media.speakingUsers.contains(member.user_id)
                                                HStack(spacing: 10) {
                                                    VDAvatar(address: member.avatar, name: member.displayName, size: 32)
                                                        .overlay(
                                                            Circle()
                                                                .strokeBorder(speaking ? VDTheme.mint : Color.clear, lineWidth: 2.5)
                                                        )
                                                    Text(member.displayName)
                                                        .font(.subheadline.weight(speaking ? .semibold : .regular))
                                                        .foregroundStyle(speaking ? VDTheme.mint : VDTheme.textPrimary)
                                                    Spacer()
                                                    if speaking {
                                                        VDPill(text: "说话中", icon: "waveform",
                                                               fg: VDTheme.mint, bg: VDTheme.mintSoft, border: VDTheme.mintBorder)
                                                    }
                                                    if member.sharing {
                                                        VDPill(text: "共享中", icon: "play.tv",
                                                               fg: VDTheme.accent, bg: VDTheme.accentSoft, border: VDTheme.accent.opacity(0.35))
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 100)
                    }
                } else {
                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.2)
                            .tint(VDTheme.mint)
                        Text(store.reconnecting ? "正在重新连接..." : store.phase == .leaving ? "正在离开频道..." : "正在建立安全语音连接...")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(VDTheme.textPrimary)
                        if let source = store.tokenSource {
                            VDPill(text: source, icon: "checkmark.shield.fill")
                        }
                        if store.phase == .connecting {
                            Button("取消连接") { Task { await store.leave() } }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(VDTheme.danger)
                                .padding(.top, 8)
                        }
                    }
                }
            }
            .navigationTitle(store.channel?.name ?? "语音频道")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        store.showVoiceStage = false
                    } label: {
                        Label("收起", systemImage: "chevron.down")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if store.phase == .listening && !expanded {
                    callDock
                }
            }
        }
    }

    private var callDock: some View {
        HStack(spacing: store.media.voiceMode == .pushToTalk && store.mic ? 14 : 24) {
            micButton
            if store.media.voiceMode == .pushToTalk && store.mic {
                pttHoldPill
            }
            muteButton
            Button {
                Task { await store.leave() }
            } label: {
                Image(systemName: "phone.down.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(VDTheme.danger, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("离开频道")
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .background(VDTheme.cardElevated.opacity(0.95), in: Capsule())
        .overlay(Capsule().strokeBorder(VDTheme.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .padding(.bottom, 10)
    }

    private var pttHoldPill: some View {
        let active = store.media.pttPressed
        return HStack(spacing: 6) {
            Image(systemName: active ? "waveform" : "hand.tap.fill")
                .font(.subheadline.weight(.semibold))
            Text(active ? "正在发言" : "按住说话")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(active ? Color.black : VDTheme.textPrimary)
        .padding(.horizontal, 18)
        .frame(height: 52)
        .background(active ? VDTheme.mint : VDTheme.accentSoft, in: Capsule())
        .overlay(Capsule().strokeBorder(active ? VDTheme.mint : VDTheme.accent.opacity(0.45), lineWidth: 1))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in store.setPTTPressed(true) }
                .onEnded { _ in store.setPTTPressed(false) }
        )
    }

    private var micButton: some View {
        let isLiveTx = store.mic && store.media.transmitting
        let isGated = store.mic && !store.media.transmitting
        return Button {
            if store.invisible && !store.mic {
                confirmMic = true
            } else {
                Task { await store.toggleMic() }
            }
        } label: {
            Image(systemName: store.mic ? "mic.fill" : "mic.slash.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(isLiveTx ? Color.black : (isGated ? VDTheme.amber : VDTheme.textPrimary))
                .frame(width: 52, height: 52)
                .background(
                    isLiveTx ? VDTheme.mint : (isGated ? VDTheme.amberSoft : Color.white.opacity(0.10)),
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(isGated ? VDTheme.amber.opacity(0.6) : Color.clear, lineWidth: 1.5)
                )
        }
        .buttonStyle(.plain)
        .disabled(store.micPending)
        .accessibilityLabel(store.mic ? "关闭麦克风" : "打开麦克风")
        .confirmationDialog("开麦将公开 RTC 身份", isPresented: $confirmMic, titleVisibility: .visible) {
            Button("转为 RTC 可见并开麦") { Task { await store.toggleMic() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(store.signalingInChannel
                 ? "开麦后，RTC 其他成员也能看到你并听到声音。"
                 : "频道内成员将能听到你的声音并在 RTC 中看到你；黑盒频道成员列表仍不会显示你。")
        }
    }

    private var muteButton: some View {
        Button {
            store.togglePlayback()
        } label: {
            Image(systemName: store.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(store.muted ? Color.black : VDTheme.textPrimary)
                .frame(width: 52, height: 52)
                .background(store.muted ? VDTheme.amber : Color.white.opacity(0.10), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(store.muted ? "恢复收听" : "静音收听")
    }

    private func volumeSlider(screen: Bool) -> some View {
        let value = Binding<Double>(
            get: { store.media.volume(screen: screen) },
            set: { store.media.changeVolume(screen: screen, value: $0) }
        )
        return HStack(spacing: 10) {
            Image(systemName: screen ? "tv" : "person.wave.2")
                .font(.subheadline)
                .foregroundStyle(VDTheme.textSecondary)
                .frame(width: 22)
            Text(screen ? "共享" : "人声")
                .font(.caption.weight(.medium))
                .foregroundStyle(VDTheme.textSecondary)
                .frame(width: 30, alignment: .leading)
            Slider(value: value, in: 0...200, step: 5)
                .tint(screen ? VDTheme.accent : VDTheme.mint)
            Text("\(Int(value.wrappedValue))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(VDTheme.textPrimary)
                .frame(width: 42, alignment: .trailing)
        }
    }

    private var sharedSound: Binding<Bool> {
        Binding(get: { store.media.sharedSound }, set: { enabled in
            store.media.sharedSound = enabled
            store.media.syncAudio()
            store.objectWillChange.send()
        })
    }
}

private struct AudioProcessingCard: View {
    @ObservedObject var store: VoiceStore
    let showLiveMeter: Bool

    var body: some View {
        let media = store.media
        VDCard(padding: 14) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("降噪与麦克风门限", systemImage: "waveform.badge.mic")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(VDTheme.textPrimary)
                    Spacer()
                    if showLiveMeter {
                        statusBadge
                    }
                }

                if showLiveMeter {
                    MicLevelMeter(
                        levelDB: store.mic ? media.localLevelDB : -100,
                        thresholdDB: media.gateThresholdDB,
                        showGate: media.voiceMode == .freeTalk && media.voiceGateEnabled,
                        micActive: store.mic,
                        transmitting: media.transmitting
                    )
                }

                // ANS Noise Suppression picker
                VStack(alignment: .leading, spacing: 6) {
                    Text("AI 降噪档位（ANS）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(VDTheme.textSecondary)
                    HStack(spacing: 6) {
                        ForEach(AnsLevel.allCases) { level in
                            let selected = media.ansLevel == level
                            Button {
                                media.setAnsLevel(level)
                            } label: {
                                Text(level.label)
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .foregroundStyle(selected ? Color.black : VDTheme.textPrimary)
                                    .background(selected ? VDTheme.mint : Color.white.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(selected ? VDTheme.mint : VDTheme.border, lineWidth: 0.8)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Input mode picker: Free Talk vs Push-to-Talk
                VStack(alignment: .leading, spacing: 6) {
                    Text("发言方式")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(VDTheme.textSecondary)
                    HStack(spacing: 8) {
                        ForEach(VoiceInputMode.allCases) { mode in
                            let selected = media.voiceMode == mode
                            Button {
                                media.setVoiceMode(mode)
                            } label: {
                                Label(mode.label, systemImage: mode == .freeTalk ? "mic.fill" : "hand.tap.fill")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .foregroundStyle(selected ? Color.black : VDTheme.textPrimary)
                                    .background(selected ? VDTheme.accent : Color.white.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Voice Gate controls (Free-talk mode)
                if media.voiceMode == .freeTalk {
                    Divider().overlay(VDTheme.border)
                    Toggle(isOn: Binding(
                        get: { media.voiceGateEnabled },
                        set: { media.setVoiceGateEnabled($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("语音门限（噪音门）")
                                .font(.subheadline.weight(.medium))
                            Text("低于门限时自动静音，防止环境声或键盘声漏麦")
                                .font(.caption2)
                                .foregroundStyle(VDTheme.textSecondary)
                        }
                    }

                    if media.voiceGateEnabled {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Text("触发门限")
                                    .font(.caption)
                                    .foregroundStyle(VDTheme.textSecondary)
                                    .frame(width: 56, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { media.gateThresholdDB },
                                        set: { media.setGateThresholdDB($0) }
                                    ),
                                    in: -70...(-15),
                                    step: 1
                                )
                                .tint(VDTheme.amber)
                                Text("\(Int(media.gateThresholdDB)) dB")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(VDTheme.textPrimary)
                                    .frame(width: 48, alignment: .trailing)
                            }

                            HStack(spacing: 10) {
                                Text("保持延迟")
                                    .font(.caption)
                                    .foregroundStyle(VDTheme.textSecondary)
                                    .frame(width: 56, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { media.gateHoldMs },
                                        set: { media.setGateHoldMs($0) }
                                    ),
                                    in: 150...1000,
                                    step: 50
                                )
                                .tint(VDTheme.mint)
                                Text("\(Int(media.gateHoldMs)) ms")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(VDTheme.textPrimary)
                                    .frame(width: 48, alignment: .trailing)
                            }

                            Toggle(isOn: Binding(
                                get: { media.gateUseVAD },
                                set: { media.setGateUseVAD($0) }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("仅人声触发（VAD）")
                                        .font(.caption.weight(.medium))
                                    Text("同时检测到人声才打开门限，过滤敲击/碰撞杂音")
                                        .font(.caption2)
                                        .foregroundStyle(VDTheme.textSecondary)
                                }
                            }
                        }
                    }
                } else {
                    Text("开启麦克风后，长按底部「按住说话」按钮即可即时发言，松开立即静音。")
                        .font(.caption)
                        .foregroundStyle(VDTheme.textSecondary)
                }

                Divider().overlay(VDTheme.border)

                // Microphone capture gain
                HStack(spacing: 10) {
                    Image(systemName: "mic.fill")
                        .font(.caption)
                        .foregroundStyle(VDTheme.textSecondary)
                        .frame(width: 18)
                    Text("输入增益")
                        .font(.caption)
                        .foregroundStyle(VDTheme.textSecondary)
                        .frame(width: 52, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { media.micGain },
                            set: { media.setMicGain($0) }
                        ),
                        in: 0...200,
                        step: 5
                    )
                    .tint(VDTheme.mint)
                    Text("\(Int(media.micGain))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(VDTheme.textPrimary)
                        .frame(width: 42, alignment: .trailing)
                }
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        let media = store.media
        if !store.mic {
            VDPill(text: "未开麦", fg: VDTheme.textSecondary, bg: Color.white.opacity(0.06), border: VDTheme.border)
        } else if media.voiceMode == .pushToTalk {
            VDPill(
                text: media.pttPressed ? "按键发言中" : "等待按住",
                icon: media.pttPressed ? "waveform" : "hand.tap",
                fg: media.pttPressed ? VDTheme.mint : VDTheme.accent,
                bg: media.pttPressed ? VDTheme.mintSoft : VDTheme.accentSoft,
                border: media.pttPressed ? VDTheme.mintBorder : VDTheme.accent.opacity(0.4)
            )
        } else if media.voiceGateEnabled {
            VDPill(
                text: media.transmitting ? "已触发发送" : "门限静音中",
                icon: media.transmitting ? "waveform" : "speaker.slash",
                fg: media.transmitting ? VDTheme.mint : VDTheme.amber,
                bg: media.transmitting ? VDTheme.mintSoft : VDTheme.amberSoft,
                border: media.transmitting ? VDTheme.mintBorder : VDTheme.amber.opacity(0.4)
            )
        } else {
            VDPill(text: "自由发言中", icon: "waveform")
        }
    }
}

private struct MicLevelMeter: View {
    let levelDB: Int
    let thresholdDB: Double
    let showGate: Bool
    let micActive: Bool
    let transmitting: Bool

    private var normalizedLevel: CGFloat {
        guard micActive else { return 0 }
        let clamped = min(max(Double(levelDB), -70), 0)
        return CGFloat((clamped + 70.0) / 70.0)
    }

    private var normalizedGate: CGFloat {
        let clamped = min(max(thresholdDB, -70), 0)
        return CGFloat((clamped + 70.0) / 70.0)
    }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(VDTheme.input)
                    Capsule()
                        .fill(transmitting ? VDTheme.mint : (micActive ? VDTheme.amber : Color.white.opacity(0.15)))
                        .frame(width: max(0, geo.size.width * normalizedLevel))
                        .animation(.easeOut(duration: 0.08), value: normalizedLevel)
                    if showGate {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.white)
                            .frame(width: 2.5, height: 14)
                            .offset(x: max(0, min(geo.size.width - 2.5, geo.size.width * normalizedGate - 1.25)))
                    }
                }
            }
            .frame(height: 10)

            HStack {
                Text("-70 dB")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(VDTheme.textSecondary)
                Spacer()
                Text(micActive ? "实时 \(levelDB) dB" : "开启麦克风后显示实时电平")
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(transmitting ? VDTheme.mint : VDTheme.textSecondary)
                Spacer()
                Text("0 dB")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(VDTheme.textSecondary)
            }
        }
    }
}
