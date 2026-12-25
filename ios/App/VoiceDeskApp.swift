import SwiftUI
import AVFoundation
import AVKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait
    @MainActor static var activeStagePresentationID: UUID?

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
        let appScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let activeScenes = appScenes.filter { $0.activationState == .foregroundActive }
        for windowScene in (activeScenes.isEmpty ? appScenes : activeScenes) {
            if let root = windowScene.keyWindow?.rootViewController {
                var top: UIViewController = root
                while let presented = top.presentedViewController, !presented.isBeingDismissed {
                    top = presented
                }
                top.setNeedsUpdateOfSupportedInterfaceOrientations()
                if top !== root {
                    root.setNeedsUpdateOfSupportedInterfaceOrientations()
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
    @State private var channelPasswordInput = ""

    var body: some Scene {
        WindowGroup {
            MainTabShell(store: store)
                .preferredColorScheme(VDTheme.scheme)
                .tint(VDTheme.mint)
                .task { await store.restoreLogin() }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        store.handleForegroundResume()
                    }
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    var tick = 0
                    while !Task.isCancelled {
                        await store.refreshRoster(includeRooms: tick % 3 == 0)
                        if tick > 0 && tick % 60 == 0 {
                            await store.autoRenewCredentialsIfNeeded()
                        }
                        tick += 1
                        let interval = (store.showVoiceStage && store.media.selected != nil) ? 20 : 12
                        do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                    }
                }
                .onChange(of: scenePhase == .active && (store.media.selected != nil || store.localShareMode != .none), initial: true) { _, keepAwake in
                    UIApplication.shared.isIdleTimerDisabled = keepAwake
                }
                .alert("VoiceDesk", isPresented: Binding(
                    get: { store.error != nil && !store.showVoiceStage && !store.showLoginSheet && !store.showOopzLoginSheet },
                    set: { if !$0 { store.error = nil } }
                ), actions: { Button("好") { store.error = nil } },
                   message: { Text(store.error ?? "") })
                .alert("暂无缓存凭据（已拦截信令）", isPresented: Binding(
                    get: { store.pendingStealthJoin != nil },
                    set: { if !$0 { store.pendingStealthJoin = nil } }
                ), presenting: store.pendingStealthJoin, actions: { pending in
                    Button(pending.channel.count > 0 ? "仍然短暂取票并进入" : "短暂取票并隐身进入",
                           role: pending.channel.count > 0 ? .destructive : nil) {
                        Task { await store.confirmPendingStealthJoin(pending) }
                    }
                    Button("取消", role: .cancel) { store.pendingStealthJoin = nil }
                }, message: { pending in
                    let ttlText = pending.room.platform == .oopz ? "46 小时" : "11.5 小时"
                    let platName = pending.room.platform == .oopz ? "Oopz" : "黑盒"
                    if pending.channel.count > 0 {
                        Text("「\(pending.channel.name)」暂无缓存凭据，且当前有 \(pending.channel.count) 人！继续将会向\(platName)短暂进出一次频道取票，之后 \(ttlText)零痕迹。")
                    } else {
                        Text("「\(pending.channel.name)」暂无缓存凭据（当前无人）。点击继续会短暂进出一次频道获取 \(ttlText)凭据，之后可完全零痕迹隐身进入。")
                    }
                })
                .alert("输入 Oopz 频道密码", isPresented: Binding(
                    get: { store.pendingPasswordJoin != nil },
                    set: { if !$0 { store.pendingPasswordJoin = nil } }
                ), presenting: store.pendingPasswordJoin, actions: { pending in
                    SecureField("频道密码", text: $channelPasswordInput)
                    Button("加入频道") {
                        let pwd = channelPasswordInput
                        channelPasswordInput = ""
                        Task { await store.confirmPendingPasswordJoin(pending, password: pwd) }
                    }
                    Button("取消", role: .cancel) {
                        channelPasswordInput = ""
                        store.pendingPasswordJoin = nil
                    }
                }, message: { pending in
                    Text("「\(pending.channel.name)」需要密码才能进入。")
                })
                .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { notification in
                    guard let scene = notification.object as? UIWindowScene,
                          scene.session.role == .windowApplication else { return }
                    let remaining = UIApplication.shared.connectedScenes.contains {
                        ($0 as? UIWindowScene)?.session.role == .windowApplication && $0 !== scene
                    }
                    guard !remaining else { return }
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
            .sheet(isPresented: $store.showLoginSheet) {
                LoginSheet(store: store)
            }
            .background(
                Color.clear
                    .sheet(isPresented: $store.showOopzLoginSheet) {
                        OopzLoginSheet(store: store)
                    }
            )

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
                .preferredColorScheme(VDTheme.scheme)
        }
        .sheet(item: Binding(
            get: { (store.showLoginSheet || store.showOopzLoginSheet) ? nil : store.activeCaptcha },
            set: { if $0 == nil { store.activeCaptcha = nil } }
        )) { challenge in
            TencentCaptchaSheet(challenge: challenge)
                .preferredColorScheme(VDTheme.scheme)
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
                        .background(VDTheme.textPrimary.opacity(0.08), in: Circle())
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
    @State private var showFindOopzArea = false
    @State private var findAreaCode = ""
    @State private var findAreaIsInvite = false

    private var filteredRooms: [VoiceRoom] {
        let base = store.allCombinedRooms
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        return base.filter { room in
            room.name.localizedCaseInsensitiveContains(q) ||
                room.room_id.contains(q) ||
                (room.areaCode?.contains(q) == true) ||
                (room.members ?? []).contains { $0.displayName.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ThemeBackdrop()
                if !store.didLoadAnyPlatform {
                    WelcomeSignInView(store: store, openSettings: openSettings)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            // Platform filter strip
                            HStack(spacing: 6) {
                                ForEach(VoiceStore.PlatformFilter.allCases) { item in
                                    let active = store.platformFilter == item
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.15)) {
                                            store.platformFilter = item
                                        }
                                    } label: {
                                        Text(item.rawValue)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(active ? VDTheme.onAction : VDTheme.textSecondary)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 7)
                                            .background(active ? VDTheme.mint : VDTheme.card, in: Capsule())
                                            .overlay(Capsule().strokeBorder(active ? VDTheme.mint : VDTheme.border))
                                    }
                                    .buttonStyle(.plain)
                                }
                                Spacer()
                                if let oopz = store.oopzAuth {
                                    Button {
                                        Task { await store.toggleOopzStealth() }
                                    } label: {
                                        VDPill(
                                            text: oopz.stealth ? "Oopz 隐身" : "Oopz 在线",
                                            icon: oopz.stealth ? "moon.fill" : "circle.fill",
                                            fg: oopz.stealth ? VDTheme.amber : VDTheme.mint,
                                            bg: oopz.stealth ? VDTheme.amberSoft : VDTheme.mintSoft,
                                            border: oopz.stealth ? VDTheme.amber.opacity(0.4) : VDTheme.mintBorder
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(store.oopzStealthBusy)
                                }
                            }

                            if !store.favorites.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("收藏频道")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(VDTheme.textSecondary)
                                        .padding(.horizontal, 4)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 12) {
                                            ForEach(store.favorites) { fav in
                                                if let room = store.findRoom(by: fav.roomID) {
                                                    FavoriteCard(store: store, favorite: fav, room: room)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("房间与域 · \(filteredRooms.count)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(VDTheme.textSecondary)
                                    Spacer()
                                    if store.loading || store.oopzLoading {
                                        ProgressView().controlSize(.small)
                                    }
                                }
                                .padding(.horizontal, 4)

                                if filteredRooms.isEmpty {
                                    VDCard {
                                        VStack(spacing: 10) {
                                            Text(emptyListMessage)
                                                .font(.subheadline)
                                                .foregroundStyle(VDTheme.textSecondary)
                                                .multilineTextAlignment(.center)
                                            if store.platformFilter == .oopz && store.oopzAuth == nil {
                                                Button("登录 Oopz 账号") {
                                                    store.showOopzLoginSheet = true
                                                }
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(VDTheme.onAction)
                                                .padding(.horizontal, 16)
                                                .padding(.vertical, 8)
                                                .background(VDTheme.mint, in: Capsule())
                                            } else if store.platformFilter == .xhh && store.currentUserID.isEmpty {
                                                Button("登录小黑盒账号") {
                                                    store.showLoginSheet = true
                                                }
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(VDTheme.onAction)
                                                .padding(.horizontal, 16)
                                                .padding(.vertical, 8)
                                                .background(VDTheme.mint, in: Capsule())
                                            }
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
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
                        if !store.currentUserID.isEmpty { await store.discover() }
                        if store.oopzAuth != nil { await store.discoverOopzAreas() }
                    }
                    .searchable(text: $searchText, prompt: "搜索房间、域号或成员")
                }
            }
            .navigationTitle("VoiceDesk")
            .navigationDestination(for: String.self) { roomID in
                if let room = store.findRoom(by: roomID) {
                    RoomDetailView(store: store, initialRoom: room)
                }
            }
            .toolbar {
                if store.didLoadAnyPlatform {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if store.oopzAuth != nil {
                            Button {
                                showFindOopzArea = true
                            } label: {
                                Image(systemName: "plus.magnifyingglass")
                            }
                            .accessibilityLabel("查找 Oopz 域")
                        }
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
            .alert("查找并添加 Oopz 域", isPresented: $showFindOopzArea) {
                TextField("输入 Oopz 域号或邀请码", text: $findAreaCode)
                Button("按域号查找") {
                    let code = findAreaCode
                    findAreaCode = ""
                    Task { _ = await store.findAndAddOopzArea(code: code, isInvite: false) }
                }
                Button("按邀请码查找") {
                    let code = findAreaCode
                    findAreaCode = ""
                    Task { _ = await store.findAndAddOopzArea(code: code, isInvite: true) }
                }
                Button("取消", role: .cancel) { findAreaCode = "" }
            } message: {
                Text("添加后的 Oopz 域会显示在列表中，可随时查看语音频道。")
            }
        }
    }

    private var emptyListMessage: String {
        if !searchText.isEmpty { return "没有匹配的房间或 Oopz 域" }
        if store.platformFilter == .oopz && store.oopzAuth == nil { return "尚未登录 Oopz 账号" }
        if store.platformFilter == .xhh && store.currentUserID.isEmpty { return "尚未登录小黑盒账号" }
        return "当前账号下暂无房间或域"
    }
}

private enum LoginMethod: String, CaseIterable, Identifiable {
    case sms = "短信"
    case password = "密码"
    case qr = "扫码"
    case cookie = "Cookie"
    var id: String { rawValue }
}

private struct LoginPanelView: View {
    @ObservedObject var store: VoiceStore
    var onLoggedIn: (() -> Void)? = nil

    private static let areaCodes: [(code: String, label: String)] = [
        ("+86", "+86 中国大陆"),
        ("+852", "+852 中国香港"),
        ("+853", "+853 中国澳门"),
        ("+886", "+886 中国台湾"),
        ("+1", "+1 美国/加拿大"),
        ("+81", "+81 日本"),
        ("+82", "+82 韩国")
    ]

    @State private var method: LoginMethod = .sms
    @State private var phoneCode = "+86"
    @State private var phoneNum = ""
    @State private var smsCode = ""
    @State private var password = ""
    @State private var cookieInput = ""
    @State private var rememberLogin = true

    @State private var sendingSMS = false
    @State private var submitting = false
    @State private var smsCooldown = 0
    @State private var cooldownTask: Task<Void, Never>?

    @State private var qrInfo: QRLoginInfo?
    @State private var qrLoading = false
    @State private var qrStatusText = "正在获取登录二维码..."
    @State private var qrScanned = false
    @State private var qrExpired = false
    @State private var qrTask: Task<Void, Never>?

    @State private var localError: String?
    @State private var infoMessage: String?

    private var busy: Bool {
        submitting || store.loading || store.phase != .idle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                ForEach(LoginMethod.allCases) { item in
                    let active = method == item
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            method = item
                        }
                    } label: {
                        Text(item.rawValue)
                            .font(.subheadline.weight(active ? .semibold : .medium))
                            .foregroundStyle(active ? .black : VDTheme.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                active ? VDTheme.mint : Color.clear,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(submitting || store.loading)
                }
            }
            .padding(4)
            .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

            switch method {
            case .sms:
                smsForm
            case .password:
                passwordForm
            case .qr:
                qrForm
            case .cookie:
                cookieForm
            }

            if method != .qr {
                Toggle("用本机钥匙串记住登录", isOn: $rememberLogin)
                    .font(.subheadline)
                    .disabled(busy)
            }

            if let info = infoMessage, !info.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(VDTheme.mint)
                    Text(info)
                        .font(.caption)
                        .foregroundStyle(VDTheme.mint)
                }
            }

            if let err = localError, !err.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(VDTheme.danger)
                        .padding(.top, 1)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(VDTheme.danger)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VDTheme.dangerSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VDTheme.danger.opacity(0.35)))
            }
        }
        .onChange(of: method) { _, newValue in
            localError = nil
            infoMessage = nil
            if newValue == .qr {
                startQRLogin()
            } else {
                stopQRPolling()
            }
        }
        .onDisappear {
            stopQRPolling()
            cooldownTask?.cancel()
            cooldownTask = nil
        }
    }

    private var phoneInputRow: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(Self.areaCodes, id: \.code) { item in
                    Button(item.label) { phoneCode = item.code }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(phoneCode)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(VDTheme.textPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
            }
            .disabled(busy)

            TextField("请输入手机号", text: $phoneNum)
                .keyboardType(.numberPad)
                .textContentType(.telephoneNumber)
                .autocorrectionDisabled()
                .padding(12)
                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                .disabled(busy)
        }
    }

    private var smsForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            phoneInputRow

            HStack(spacing: 8) {
                TextField("短信验证码", text: $smsCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                    .disabled(busy)

                Button {
                    Task { await sendSMSCode() }
                } label: {
                    Group {
                        if sendingSMS {
                            ProgressView().controlSize(.small).tint(VDTheme.mint)
                        } else if smsCooldown > 0 {
                            Text("\(smsCooldown)s 后重发")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(VDTheme.textSecondary)
                        } else {
                            Text("获取验证码")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.mint)
                        }
                    }
                    .frame(minWidth: 92)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .background(VDTheme.mintSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.mintBorder))
                }
                .buttonStyle(.plain)
                .disabled(sendingSMS || smsCooldown > 0 || phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                .opacity((smsCooldown > 0 || phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? 0.55 : 1)
            }

            primarySubmitButton(
                title: submitting || store.loading ? "正在登录..." : "手机号登录",
                icon: "arrow.right.circle.fill",
                disabled: phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    smsCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy
            ) {
                Task { await submitSMSLogin() }
            }
        }
    }

    private var passwordForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            phoneInputRow

            SecureField("请输入账号密码", text: $password)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                .disabled(busy)

            primarySubmitButton(
                title: submitting || store.loading ? "正在登录..." : "密码登录",
                icon: "lock.open.fill",
                disabled: phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    password.isEmpty || busy
            ) {
                Task { await submitPasswordLogin() }
            }
        }
    }

    private var qrForm: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.white)
                    .frame(width: 196, height: 196)
                if let qrInfo, !qrLoading {
                    QRCodeView(content: qrInfo.url)
                        .padding(12)
                        .frame(width: 196, height: 196)
                        .opacity(qrExpired ? 0.25 : 1)
                } else {
                    ProgressView().tint(VDTheme.onAction)
                }

                if qrExpired {
                    Button {
                        startQRLogin()
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.title2)
                            Text("点击刷新")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.black)
                        .padding(14)
                        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 6) {
                Image(systemName: qrScanned ? "checkmark.circle.fill" : (qrExpired ? "clock.badge.exclamationmark" : "qrcode.viewfinder"))
                    .font(.caption)
                    .foregroundStyle(qrScanned ? VDTheme.mint : (qrExpired ? VDTheme.amber : VDTheme.accent))
                Text(qrStatusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(qrScanned ? VDTheme.mint : VDTheme.textSecondary)
            }

            Toggle("用本机钥匙串记住登录", isOn: $rememberLogin)
                .font(.subheadline)
                .disabled(busy)

            ActionChip(title: qrLoading ? "获取中..." : "刷新二维码", icon: "arrow.clockwise", tint: VDTheme.accent) {
                startQRLogin()
            }
            .disabled(qrLoading || busy)
        }
    }

    private var cookieForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            SecureField("粘贴包含 user_heybox_id 的 Cookie", text: $cookieInput)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(12)
                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                .disabled(busy)

            primarySubmitButton(
                title: submitting || store.loading ? "正在加载房间..." : "使用 Cookie 登录",
                icon: "key.fill",
                disabled: cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy
            ) {
                Task { await submitCookieLogin() }
            }
        }
    }

    private func primarySubmitButton(title: String, icon: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if submitting || store.loading {
                    ProgressView().tint(VDTheme.onAction)
                } else {
                    Image(systemName: icon)
                }
                Text(title).fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .foregroundStyle(VDTheme.onAction)
            .background(VDTheme.mint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    private func startCooldown(_ seconds: Int) {
        cooldownTask?.cancel()
        smsCooldown = max(seconds, 15)
        cooldownTask = Task {
            while !Task.isCancelled && smsCooldown > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                if smsCooldown > 0 { smsCooldown -= 1 }
            }
        }
    }

    private func resolveHeyboxChallenge(mode rawMode: String?, appID: String?) async throws -> (ticket: String, randstr: String, xhhTokenID: String)? {
        let mode: CaptchaChallengeMode = (rawMode == "device") ? .device : .captcha
        guard let result = await store.requestCaptcha(appID: appID ?? "", mode: mode, provider: .heybox) else {
            return nil
        }
        if mode == .device {
            let exchanged = try await Signal.exchangeDeviceToken(smDeviceID: result.smDeviceID)
            return ("", "", exchanged.x_xhh_tokenid)
        }
        var tokenID = ""
        if !result.smDeviceID.isEmpty,
           let exchanged = try? await Signal.exchangeDeviceToken(smDeviceID: result.smDeviceID) {
            tokenID = exchanged.x_xhh_tokenid
        }
        return (result.ticket, result.randstr, tokenID)
    }

    private func sendSMSCode() async {
        let trimmedPhone = phoneNum.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty, !sendingSMS else { return }
        localError = nil
        infoMessage = nil
        sendingSMS = true
        defer { sendingSMS = false }
        let cookieHint = store.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            var ticket = ""
            var randstr = ""
            var xhhTokenID = ""
            var res = try await Signal.sendSMS(phoneCode: phoneCode, phoneNum: trimmedPhone, cookieHint: cookieHint)
            for _ in 0..<3 where res.captcha_required == true {
                guard let challenge = try await resolveHeyboxChallenge(mode: res.challenge_mode, appID: res.appid) else {
                    localError = "已取消安全验证"
                    return
                }
                if !challenge.ticket.isEmpty && !challenge.randstr.isEmpty {
                    ticket = challenge.ticket
                    randstr = challenge.randstr
                }
                if !challenge.xhhTokenID.isEmpty {
                    xhhTokenID = challenge.xhhTokenID
                }
                res = try await Signal.sendSMS(
                    phoneCode: phoneCode, phoneNum: trimmedPhone,
                    ticket: ticket, randstr: randstr,
                    xhhTokenID: xhhTokenID, cookieHint: cookieHint
                )
            }
            if res.sent == true {
                startCooldown(res.remain_time ?? 60)
                infoMessage = (res.msg?.isEmpty == false ? res.msg : nil) ?? "验证码已发送，请查收短信"
            } else if res.captcha_required == true {
                localError = "安全验证未能完成，请稍后重试"
            } else {
                localError = (res.msg?.isEmpty == false ? res.msg : nil) ?? "发送验证码失败"
            }
        } catch {
            localError = error.localizedDescription
        }
    }

    private func submitSMSLogin() async {
        let trimmedPhone = phoneNum.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = smsCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty, !trimmedCode.isEmpty, !busy else { return }
        localError = nil
        infoMessage = nil
        submitting = true
        defer { submitting = false }
        let cookieHint = store.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            var ticket = ""
            var randstr = ""
            var xhhTokenID = ""
            var res = try await Signal.loginSMS(phoneCode: phoneCode, phoneNum: trimmedPhone, code: trimmedCode, cookieHint: cookieHint)
            for _ in 0..<3 where res.captcha_required == true {
                guard let challenge = try await resolveHeyboxChallenge(mode: res.challenge_mode, appID: res.appid) else {
                    localError = "已取消安全验证"
                    return
                }
                if !challenge.ticket.isEmpty && !challenge.randstr.isEmpty {
                    ticket = challenge.ticket
                    randstr = challenge.randstr
                }
                if !challenge.xhhTokenID.isEmpty {
                    xhhTokenID = challenge.xhhTokenID
                }
                res = try await Signal.loginSMS(
                    phoneCode: phoneCode, phoneNum: trimmedPhone, code: trimmedCode,
                    ticket: ticket, randstr: randstr,
                    xhhTokenID: xhhTokenID, cookieHint: cookieHint
                )
            }
            guard res.logged_in == true, let cookie = res.cookie, !cookie.isEmpty else {
                localError = res.captcha_required == true ? "安全验证未能完成，请稍后重试" : "登录失败，请检查验证码后重试"
                return
            }
            await store.applyNativeLogin(cookie: cookie, userID: res.user_id ?? "",
                                         nickname: res.nickname ?? "", avatar: res.avatar,
                                         rememberLogin: rememberLogin)
            onLoggedIn?()
        } catch {
            localError = error.localizedDescription
        }
    }

    private func submitPasswordLogin() async {
        let trimmedPhone = phoneNum.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty, !password.isEmpty, !busy else { return }
        localError = nil
        infoMessage = nil
        submitting = true
        defer { submitting = false }
        let cookieHint = store.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            var ticket = ""
            var randstr = ""
            var xhhTokenID = ""
            var res = try await Signal.loginPassword(phoneCode: phoneCode, phoneNum: trimmedPhone, password: password, cookieHint: cookieHint)
            for _ in 0..<3 where res.captcha_required == true {
                guard let challenge = try await resolveHeyboxChallenge(mode: res.challenge_mode, appID: res.appid) else {
                    localError = "已取消安全验证"
                    return
                }
                if !challenge.ticket.isEmpty && !challenge.randstr.isEmpty {
                    ticket = challenge.ticket
                    randstr = challenge.randstr
                }
                if !challenge.xhhTokenID.isEmpty {
                    xhhTokenID = challenge.xhhTokenID
                }
                res = try await Signal.loginPassword(
                    phoneCode: phoneCode, phoneNum: trimmedPhone, password: password,
                    ticket: ticket, randstr: randstr,
                    xhhTokenID: xhhTokenID, cookieHint: cookieHint
                )
            }
            guard res.logged_in == true, let cookie = res.cookie, !cookie.isEmpty else {
                localError = res.captcha_required == true ? "安全验证未能完成，请稍后重试" : "登录失败，请检查账号和密码"
                return
            }
            await store.applyNativeLogin(cookie: cookie, userID: res.user_id ?? "",
                                         nickname: res.nickname ?? "", avatar: res.avatar,
                                         rememberLogin: rememberLogin)
            onLoggedIn?()
        } catch {
            localError = error.localizedDescription
        }
    }

    private func submitCookieLogin() async {
        let trimmed = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !busy else { return }
        localError = nil
        infoMessage = nil
        submitting = true
        defer { submitting = false }
        store.cookie = trimmed
        store.remember = rememberLogin
        if rememberLogin {
            _ = TicketStore.save(Data(trimmed.utf8), id: "cookie")
        }
        await store.discover()
        if store.didLoadRooms {
            store.notice = "Cookie 登录成功"
            onLoggedIn?()
        } else if let err = store.error {
            localError = err
            if store.showLoginSheet { store.error = nil }
        }
    }

    private func stopQRPolling() {
        qrTask?.cancel()
        qrTask = nil
    }

    private func startQRLogin() {
        stopQRPolling()
        localError = nil
        infoMessage = nil
        qrLoading = true
        qrScanned = false
        qrExpired = false
        qrStatusText = "正在获取登录二维码..."
        qrTask = Task {
            let cookieHint = store.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let info = try await Signal.fetchLoginQR(cookieHint: cookieHint)
                if Task.isCancelled { return }
                qrInfo = info
                qrLoading = false
                qrStatusText = "请使用小黑盒或微信扫一扫登录"
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1.5))
                    if Task.isCancelled { return }
                    let poll = try await Signal.pollLoginQR(info.qr, cookieHint: cookieHint)
                    if Task.isCancelled { return }
                    switch poll.state {
                    case "ok":
                        guard let cookie = poll.cookie, !cookie.isEmpty else {
                            qrExpired = true
                            localError = "登录结果缺少账号凭证"
                            return
                        }
                        submitting = true
                        await store.applyNativeLogin(cookie: cookie, userID: poll.user_id ?? "",
                                                     nickname: poll.nickname ?? "", avatar: poll.avatar,
                                                     rememberLogin: rememberLogin)
                        submitting = false
                        onLoggedIn?()
                        return
                    case "scan":
                        qrScanned = true
                        qrStatusText = "已扫码，请在小黑盒中确认登录"
                    case "wait":
                        qrScanned = false
                        qrStatusText = "请使用小黑盒或微信扫一扫登录"
                    case "expire":
                        qrExpired = true
                        qrStatusText = "二维码已过期，请点击刷新"
                        return
                    default:
                        qrExpired = true
                        qrStatusText = "扫码未完成，请刷新重试"
                        if let msg = poll.error_msg, !msg.isEmpty {
                            localError = msg
                        }
                        return
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                qrLoading = false
                qrExpired = true
                qrStatusText = "获取二维码失败，请重试"
                localError = error.localizedDescription
            }
        }
    }
}

private struct LoginSheet: View {
    @ObservedObject var store: VoiceStore

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VDCard(padding: 16) {
                        LoginPanelView(store: store) {
                            store.showLoginSheet = false
                        }
                    }
                }
                .padding(16)
            }
            .background(ThemeBackdrop())
            .navigationTitle("登录 / 切换账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { store.showLoginSheet = false }
                }
            }
        }
        .preferredColorScheme(VDTheme.scheme)
        .tint(VDTheme.mint)
        .sheet(item: $store.activeCaptcha) { challenge in
            TencentCaptchaSheet(challenge: challenge)
                .preferredColorScheme(VDTheme.scheme)
        }
        .alert("VoiceDesk", isPresented: Binding(
            get: { store.error != nil },
            set: { if !$0 { store.error = nil } }
        ), actions: { Button("好") { store.error = nil } },
           message: { Text(store.error ?? "") })
    }
}

private enum OopzLoginMethod: String, CaseIterable, Identifiable {
    case sms = "短信"
    case password = "密码"
    case qr = "扫码"
    var id: String { rawValue }
}

private struct OopzLoginPanelView: View {
    @ObservedObject var store: VoiceStore
    var onLoggedIn: (() -> Void)? = nil

    private static let areaCodes: [(code: String, label: String)] = [
        ("+86", "+86 中国大陆"),
        ("+852", "+852 中国香港"),
        ("+853", "+853 中国澳门"),
        ("+886", "+886 中国台湾"),
        ("+1", "+1 美国/加拿大"),
        ("+81", "+81 日本"),
        ("+82", "+82 韩国")
    ]

    @State private var method: OopzLoginMethod = .sms
    @State private var phoneCode = "+86"
    @State private var phoneNum = ""
    @State private var smsCode = ""
    @State private var password = ""

    @State private var sendingSMS = false
    @State private var submitting = false
    @State private var smsCooldown = 0
    @State private var cooldownTask: Task<Void, Never>?

    @State private var qrInfo: OopzQRCreateResult?
    @State private var qrLoading = false
    @State private var qrStatusText = "正在获取 Oopz 二维码..."
    @State private var qrExpired = false
    @State private var qrTask: Task<Void, Never>?

    @State private var localError: String?
    @State private var infoMessage: String?

    private var busy: Bool {
        submitting || store.oopzLoading
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                ForEach(OopzLoginMethod.allCases) { item in
                    let active = method == item
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            method = item
                        }
                    } label: {
                        Text(item.rawValue)
                            .font(.subheadline.weight(active ? .semibold : .medium))
                            .foregroundStyle(active ? .black : VDTheme.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                active ? VDTheme.accent : Color.clear,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
            .padding(4)
            .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

            switch method {
            case .sms:
                smsForm
            case .password:
                passwordForm
            case .qr:
                qrForm
            }

            if let info = infoMessage, !info.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(VDTheme.mint)
                    Text(info)
                        .font(.caption)
                        .foregroundStyle(VDTheme.mint)
                }
            }

            if let err = localError, !err.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(VDTheme.danger)
                        .padding(.top, 1)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(VDTheme.danger)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VDTheme.dangerSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VDTheme.danger.opacity(0.35)))
            }
        }
        .onChange(of: method) { _, newValue in
            localError = nil
            infoMessage = nil
            if newValue == .qr {
                startQRLogin()
            } else {
                stopQRPolling()
            }
        }
        .onDisappear {
            stopQRPolling()
            cooldownTask?.cancel()
            cooldownTask = nil
        }
    }

    private var phoneInputRow: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(Self.areaCodes, id: \.code) { item in
                    Button(item.label) { phoneCode = item.code }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(phoneCode)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(VDTheme.textPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
            }
            .disabled(busy)

            TextField("请输入 Oopz 手机号", text: $phoneNum)
                .keyboardType(.numberPad)
                .textContentType(.telephoneNumber)
                .autocorrectionDisabled()
                .padding(12)
                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                .disabled(busy)
        }
    }

    private var smsForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            phoneInputRow

            HStack(spacing: 8) {
                TextField("短信验证码", text: $smsCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                    .disabled(busy)

                Button {
                    Task { await sendSMSCode() }
                } label: {
                    Group {
                        if sendingSMS {
                            ProgressView().controlSize(.small).tint(VDTheme.accent)
                        } else if smsCooldown > 0 {
                            Text("\(smsCooldown)s 后重发")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(VDTheme.textSecondary)
                        } else {
                            Text("获取验证码")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.accent)
                        }
                    }
                    .frame(minWidth: 92)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .background(VDTheme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.accent.opacity(0.4)))
                }
                .buttonStyle(.plain)
                .disabled(sendingSMS || smsCooldown > 0 || phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                .opacity((smsCooldown > 0 || phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? 0.55 : 1)
            }

            submitButton(
                title: busy ? "正在登录 Oopz..." : "Oopz 手机号登录",
                icon: "arrow.right.circle.fill",
                disabled: phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    smsCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy
            ) {
                Task { await submitSMSLogin() }
            }
        }
    }

    private var passwordForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            phoneInputRow

            SecureField("请输入 Oopz 密码", text: $password)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                .disabled(busy)

            submitButton(
                title: busy ? "正在登录 Oopz..." : "Oopz 密码登录",
                icon: "lock.open.fill",
                disabled: phoneNum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty || busy
            ) {
                Task { await submitPasswordLogin() }
            }
        }
    }

    private var qrForm: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.white)
                    .frame(width: 196, height: 196)
                if let qrInfo, !qrLoading {
                    QRCodeView(content: qrInfo.qr_content)
                        .padding(12)
                        .frame(width: 196, height: 196)
                        .opacity(qrExpired ? 0.25 : 1)
                } else {
                    ProgressView().tint(VDTheme.onAction)
                }

                if qrExpired {
                    Button { startQRLogin() } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise.circle.fill").font(.title2)
                            Text("点击刷新").font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.black)
                        .padding(14)
                        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 6) {
                Image(systemName: qrExpired ? "clock.badge.exclamationmark" : "qrcode.viewfinder")
                    .font(.caption)
                    .foregroundStyle(qrExpired ? VDTheme.amber : VDTheme.accent)
                Text(qrStatusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(VDTheme.textSecondary)
            }

            ActionChip(title: qrLoading ? "获取中..." : "刷新二维码", icon: "arrow.clockwise", tint: VDTheme.accent) {
                startQRLogin()
            }
            .disabled(qrLoading || busy)
        }
    }

    private func submitButton(title: String, icon: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView().tint(VDTheme.onAction)
                } else {
                    Image(systemName: icon)
                }
                Text(title).fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .foregroundStyle(VDTheme.onAction)
            .background(VDTheme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    private func startCooldown(_ seconds: Int) {
        cooldownTask?.cancel()
        smsCooldown = max(seconds, 15)
        cooldownTask = Task {
            while !Task.isCancelled && smsCooldown > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                if smsCooldown > 0 { smsCooldown -= 1 }
            }
        }
    }

    private func sendSMSCode() async {
        let trimmedPhone = phoneNum.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty, !sendingSMS else { return }
        localError = nil
        infoMessage = nil
        sendingSMS = true
        defer { sendingSMS = false }
        let devID = store.oopzDeviceID
        do {
            var res = try await Signal.oopzSendSMS(phoneCode: phoneCode, phoneNum: trimmedPhone, deviceID: devID)
            if res.captcha_required == true {
                guard let ticket = await store.requestCaptcha(appID: res.appid ?? "193162446", mode: .captcha, provider: .oopz) else {
                    localError = "已取消安全验证"
                    return
                }
                res = try await Signal.oopzSendSMS(phoneCode: phoneCode, phoneNum: trimmedPhone,
                                                   ticket: ticket.ticket, randstr: ticket.randstr, deviceID: devID)
            }
            if res.sent == true {
                startCooldown(res.remain_time ?? 60)
                infoMessage = (res.msg?.isEmpty == false ? res.msg : nil) ?? "验证码已发送，请查收短信"
            } else {
                localError = (res.msg?.isEmpty == false ? res.msg : nil) ?? "发送验证码失败"
            }
        } catch {
            localError = error.localizedDescription
        }
    }

    private func submitSMSLogin() async {
        let trimmedPhone = phoneNum.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = smsCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty, !trimmedCode.isEmpty, !busy else { return }
        localError = nil
        infoMessage = nil
        submitting = true
        defer { submitting = false }
        let devID = store.oopzDeviceID
        do {
            let res = try await Signal.oopzLoginSMS(phoneCode: phoneCode, phoneNum: trimmedPhone, code: trimmedCode, deviceID: devID)
            let record = OopzAuthRecord(
                uid: res.uid,
                signature: res.signature,
                nickname: res.nickname ?? "",
                avatar: res.avatar,
                common_id: res.common_id,
                stealth: res.stealth ?? false,
                device_id: res.device_id ?? devID,
                signature_near_expired: res.signature_near_expired
            )
            await store.applyOopzLogin(record)
            onLoggedIn?()
        } catch {
            localError = error.localizedDescription
        }
    }

    private func submitPasswordLogin() async {
        let trimmedPhone = phoneNum.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty, !password.isEmpty, !busy else { return }
        localError = nil
        infoMessage = nil
        submitting = true
        defer { submitting = false }
        let devID = store.oopzDeviceID
        do {
            let res = try await Signal.oopzLoginPassword(phoneCode: phoneCode, phoneNum: trimmedPhone, password: password, deviceID: devID)
            let record = OopzAuthRecord(
                uid: res.uid,
                signature: res.signature,
                nickname: res.nickname ?? "",
                avatar: res.avatar,
                common_id: res.common_id,
                stealth: res.stealth ?? false,
                device_id: res.device_id ?? devID,
                signature_near_expired: res.signature_near_expired
            )
            await store.applyOopzLogin(record)
            onLoggedIn?()
        } catch {
            localError = error.localizedDescription
        }
    }

    private func stopQRPolling() {
        qrTask?.cancel()
        qrTask = nil
        if let code = qrInfo?.code, !code.isEmpty, !qrExpired {
            let devID = store.oopzDeviceID
            Task { await Signal.oopzCancelQR(code: code, deviceID: devID) }
        }
    }

    private func startQRLogin() {
        qrTask?.cancel()
        qrTask = nil
        localError = nil
        infoMessage = nil
        qrLoading = true
        qrExpired = false
        qrStatusText = "正在获取 Oopz 二维码..."
        let devID = store.oopzDeviceID
        qrTask = Task {
            do {
                let info = try await Signal.oopzCreateQR(deviceID: devID)
                if Task.isCancelled { return }
                qrInfo = info
                qrLoading = false
                qrStatusText = "请使用 Oopz App 扫一扫确认登录"
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1.5))
                    if Task.isCancelled { return }
                    let poll = try await Signal.oopzPollQR(code: info.code, deviceID: devID)
                    if Task.isCancelled { return }
                    if poll.confirmed, let uid = poll.uid, !uid.isEmpty, let sig = poll.signature, !sig.isEmpty {
                        qrExpired = true
                        submitting = true
                        let record = OopzAuthRecord(
                            uid: uid,
                            signature: sig,
                            nickname: poll.nickname ?? "",
                            avatar: poll.avatar,
                            common_id: poll.common_id,
                            stealth: poll.stealth ?? false,
                            device_id: devID,
                            signature_near_expired: poll.signature_near_expired
                        )
                        await store.applyOopzLogin(record)
                        submitting = false
                        onLoggedIn?()
                        return
                    } else if poll.expired || poll.cancelled {
                        qrExpired = true
                        qrStatusText = poll.cancelled ? "已取消扫码，请刷新重试" : "二维码已过期，请点击刷新"
                        return
                    } else if let msg = poll.message, !msg.isEmpty {
                        qrStatusText = msg
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                qrLoading = false
                qrExpired = true
                qrStatusText = "获取二维码失败，请重试"
                localError = error.localizedDescription
            }
        }
    }
}

private struct OopzLoginSheet: View {
    @ObservedObject var store: VoiceStore

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VDCard(padding: 16) {
                        OopzLoginPanelView(store: store) {
                            store.showOopzLoginSheet = false
                        }
                    }
                }
                .padding(16)
            }
            .background(ThemeBackdrop())
            .navigationTitle("登录 Oopz 账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { store.showOopzLoginSheet = false }
                }
            }
        }
        .preferredColorScheme(VDTheme.scheme)
        .tint(VDTheme.accent)
        .sheet(item: $store.activeCaptcha) { challenge in
            TencentCaptchaSheet(challenge: challenge)
                .preferredColorScheme(VDTheme.scheme)
        }
        .alert("VoiceDesk", isPresented: Binding(
            get: { store.error != nil },
            set: { if !$0 { store.error = nil } }
        ), actions: { Button("好") { store.error = nil } },
           message: { Text(store.error ?? "") })
    }
}

private struct WelcomeSignInView: View {
    @ObservedObject var store: VoiceStore
    let openSettings: () -> Void
    @State private var selectedPlatform: VoicePlatform = .xhh

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 10) {
                    Image("AppLogo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 78, height: 78)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(VDTheme.textPrimary.opacity(0.14), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
                    Text("VoiceDesk")
                        .font(.title.bold())
                        .foregroundStyle(VDTheme.textPrimary)
                    Text("支持小黑盒与 Oopz 的隐身语音及屏幕共享客户端")
                        .font(.subheadline)
                        .foregroundStyle(VDTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 18)

                // Platform switcher
                HStack(spacing: 8) {
                    ForEach(VoicePlatform.allCases) { plat in
                        let active = selectedPlatform == plat
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) { selectedPlatform = plat }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: plat == .oopz ? "dot.radiowaves.left.and.right" : "cube.fill")
                                    .font(.caption.weight(.semibold))
                                Text(plat == .oopz ? "Oopz 账号" : "小黑盒账号")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(active ? VDTheme.onAction : VDTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                active ? (plat == .oopz ? VDTheme.accent : VDTheme.mint) : VDTheme.card,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(active ? Color.clear : VDTheme.border)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                VDCard(padding: 16) {
                    if selectedPlatform == .oopz {
                        OopzLoginPanelView(store: store)
                    } else {
                        LoginPanelView(store: store)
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
        let badge = store.cacheBadge(roomID: favorite.roomID, channelID: favorite.channelID, platform: room.platform)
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
                           bg: VDTheme.textPrimary.opacity(0.05), border: VDTheme.border)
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
                            VDPill(
                                text: room.platform.badgeText,
                                fg: room.platform == .oopz ? VDTheme.accent : VDTheme.mint,
                                bg: room.platform == .oopz ? VDTheme.accentSoft : VDTheme.mintSoft,
                                border: room.platform == .oopz ? VDTheme.accent.opacity(0.35) : VDTheme.mintBorder
                            )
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
                        } else if room.platform == .oopz, let code = room.areaCode, !code.isEmpty {
                            Text("Oopz 域号 \(code) · 点击查看语音频道")
                                .font(.caption)
                                .foregroundStyle(VDTheme.textSecondary.opacity(0.8))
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

private enum RoomDetailSection: String, CaseIterable, Identifiable {
    case voice = "语音频道"
    case chat = "文字聊天"
    case members = "域成员"
    var id: String { rawValue }
}

private struct RoomDetailView: View {
    @ObservedObject var store: VoiceStore
    let initialRoom: VoiceRoom
    @State private var section: RoomDetailSection = .voice

    private var availableSections: [RoomDetailSection] {
        initialRoom.platform == .oopz ? [.voice, .chat, .members] : [.voice, .chat]
    }

    private var accentColor: Color {
        initialRoom.platform == .oopz ? VDTheme.accent : VDTheme.mint
    }

    private var groupedVoiceChannels: [(title: String?, items: [VoiceChannel])] {
        let groupMap = Dictionary(uniqueKeysWithValues: store.channelGroups.map { ($0.group_id, $0) })
        var buckets: [String: [VoiceChannel]] = [:]
        var ungrouped = [VoiceChannel]()
        for ch in store.channels {
            if let gid = ch.groupID, !gid.isEmpty, groupMap[gid] != nil {
                buckets[gid, default: []].append(ch)
            } else {
                ungrouped.append(ch)
            }
        }
        var result = [(title: String?, items: [VoiceChannel])]()
        if !ungrouped.isEmpty {
            result.append((nil, ungrouped))
        }
        for grp in store.channelGroups {
            if let list = buckets[grp.group_id], !list.isEmpty {
                result.append((grp.name, list))
            }
        }
        return result.isEmpty && !store.channels.isEmpty ? [(nil, store.channels)] : result
    }

    var body: some View {
        Group {
            if section == .chat {
                VStack(spacing: 0) {
                    roomSectionPicker
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 8)
                    RoomChatSectionView(store: store, room: initialRoom, accent: accentColor)
                }
                .background(ThemeBackdrop())
            } else {
                ScrollView {
                    VStack(spacing: 14) {
                        roomSectionPicker

                        if initialRoom.platform == .oopz && section == .members {
                            OopzAreaMembersSectionView(store: store, areaID: initialRoom.room_id)
                        } else {
                            StealthPolicyCard(store: store, platform: initialRoom.platform)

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
                            } else if !store.channelGroups.isEmpty {
                                ForEach(Array(groupedVoiceChannels.enumerated()), id: \.offset) { _, grpSection in
                                    VStack(alignment: .leading, spacing: 10) {
                                        if let title = grpSection.title, !title.isEmpty {
                                            Text(title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(VDTheme.textSecondary)
                                                .padding(.horizontal, 4)
                                        }
                                        ForEach(grpSection.items) { channel in
                                            ChannelCard(store: store, room: initialRoom, channel: channel)
                                        }
                                    }
                                }
                            } else {
                                ForEach(store.channels) { channel in
                                    ChannelCard(store: store, room: initialRoom, channel: channel)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, store.phase != .idle ? 84 : 24)
                }
                .background(ThemeBackdrop())
                .refreshable {
                    if initialRoom.platform == .oopz && section == .members {
                        await store.loadOopzAreaMembers(areaID: initialRoom.room_id)
                    } else {
                        await store.open(initialRoom)
                    }
                }
            }
        }
        .navigationTitle(initialRoom.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: initialRoom.id) {
            section = .voice
            if store.room?.id != initialRoom.id || (store.channels.isEmpty && store.textChannels.isEmpty) {
                await store.open(initialRoom)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if store.phase == .idle && section == .voice &&
                    store.channels.contains(where: { $0.count == 0 && !$0.hasPassword && !store.hasCachedCredential(roomID: initialRoom.room_id, channelID: $0.id, platform: initialRoom.platform) }) {
                    Button {
                        Task { await store.prefetchEmptyChannels() }
                    } label: {
                        Image(systemName: "key.fill")
                    }
                    .accessibilityLabel("预取全部无人频道")
                    .disabled(store.loading || store.prefetchingChannelID != nil)
                }
                Button {
                    Task {
                        if initialRoom.platform == .oopz && section == .members {
                            await store.loadOopzAreaMembers(areaID: initialRoom.room_id)
                        } else if section == .chat, let ch = store.activeTextChannel {
                            await store.loadChatMessages(room: initialRoom, channel: ch)
                        } else {
                            await store.open(initialRoom)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.loading || store.oopzAreaMembersLoading || store.chatLoading)
            }
        }
    }

    private var roomSectionPicker: some View {
        HStack(spacing: 6) {
            ForEach(availableSections) { sec in
                let active = section == sec
                let badge: String = {
                    switch sec {
                    case .voice: return store.channels.isEmpty ? "" : " \(store.channels.count)"
                    case .chat: return store.textChannels.isEmpty ? "" : " \(store.textChannels.count)"
                    case .members: return store.oopzAreaMembers.isEmpty ? "" : " \(store.oopzAreaMembers.filter(\.online).count)"
                    }
                }()
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { section = sec }
                    if sec == .members && initialRoom.platform == .oopz && store.oopzAreaMembers.isEmpty {
                        Task { await store.loadOopzAreaMembers(areaID: initialRoom.room_id) }
                    } else if sec == .chat && store.activeTextChannel == nil, let first = store.textChannels.first {
                        Task { await store.selectTextChannel(first, in: initialRoom) }
                    }
                } label: {
                    Text(sec.rawValue + badge)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(active ? VDTheme.onAction : VDTheme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(active ? accentColor : VDTheme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(active ? Color.clear : VDTheme.border))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct OopzAreaMembersSectionView: View {
    @ObservedObject var store: VoiceStore
    let areaID: String

    var body: some View {
        let online = store.oopzAreaMembers.filter(\.online)
        let offline = store.oopzAreaMembers.filter { !$0.online }

        if store.oopzAreaMembersLoading && store.oopzAreaMembers.isEmpty {
            ProgressView("正在加载 Oopz 域成员...")
                .padding(.top, 40)
        } else if store.oopzAreaMembers.isEmpty {
            VDCard {
                Text("暂无域成员数据")
                    .font(.subheadline)
                    .foregroundStyle(VDTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            }
        } else {
            if !online.isEmpty {
                VDCard(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("在线成员", systemImage: "circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.mint)
                            Spacer()
                            Text("\(online.count) 人")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VDTheme.textSecondary)
                        }
                        ForEach(online) { member in
                            memberRow(member, online: true)
                        }
                    }
                }
            }
            if !offline.isEmpty {
                VDCard(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("离线成员", systemImage: "moon.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.textSecondary)
                            Spacer()
                            Text("\(offline.count) 人")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VDTheme.textSecondary)
                        }
                        ForEach(offline.prefix(80)) { member in
                            memberRow(member, online: false)
                        }
                    }
                }
            }
        }
    }

    private func memberRow(_ member: OopzAreaMember, online: Bool) -> some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                VDAvatar(address: member.avatar, name: member.displayName, size: 34)
                    .opacity(online ? 1 : 0.6)
                Circle()
                    .fill(online ? VDTheme.mint : Color.gray.opacity(0.6))
                    .frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(VDTheme.card, lineWidth: 1.5))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(member.displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(online ? VDTheme.textPrimary : VDTheme.textSecondary)
                    .lineLimit(1)
                if let label = member.activity_label, !label.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: member.activity_kind == "music" ? "music.note" : "gamecontroller.fill")
                            .font(.caption2)
                            .foregroundStyle(member.activity_kind == "music" ? VDTheme.mint : VDTheme.accent)
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(VDTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private struct RoomChatSectionView: View {
    @ObservedObject var store: VoiceStore
    let room: VoiceRoom
    let accent: Color
    @Environment(\.openURL) private var openURL
    @State private var draft = ""
    @State private var replyTarget: ChatMessage?
    @State private var previewItem: VDChatImagePreviewItem?
    @State private var suppressNextAutoScroll = false

    private static let todayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let thisYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static let linkDetector: NSDataDetector? = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private var orderedTextChannels: [VoiceChannel] {
        guard !store.channelGroups.isEmpty else { return store.textChannels }
        let groupRank = Dictionary(uniqueKeysWithValues: store.channelGroups.enumerated().map { ($0.element.group_id, $0.offset) })
        return store.textChannels.enumerated().sorted { lhs, rhs in
            let lr = lhs.element.groupID.flatMap { groupRank[$0] } ?? -1
            let rr = rhs.element.groupID.flatMap { groupRank[$0] } ?? -1
            if lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func groupName(for channel: VoiceChannel) -> String? {
        guard let gid = channel.groupID, !gid.isEmpty else { return nil }
        return store.channelGroups.first(where: { $0.group_id == gid })?.name
    }

    private func formatTimestamp(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return Self.todayFormatter.string(from: date)
        }
        if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            return Self.thisYearFormatter.string(from: date)
        }
        return Self.fullDateFormatter.string(from: date)
    }

    private func linkedAttributedText(_ text: String) -> AttributedString {
        var attr = AttributedString(text)
        guard let detector = Self.linkDetector else { return attr }
        let ns = text as NSString
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        for match in matches {
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let swiftRange = Range(match.range, in: text),
                  let attrRange = Range(swiftRange, in: attr) else { continue }
            attr[attrRange].link = url
            attr[attrRange].foregroundColor = accent
            attr[attrRange].underlineStyle = .single
        }
        return attr
    }

    private var selfUserID: String {
        room.platform == .oopz ? (store.oopzAuth?.uid ?? "") : store.currentUserID
    }

    var body: some View {
        let channels = orderedTextChannels
        let activeID = store.activeTextChannel?.id ?? ""

        VStack(spacing: 0) {
            if store.loading && channels.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView("正在读取文字频道...")
                    Spacer()
                }
            } else if channels.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "number")
                        .font(.title2)
                        .foregroundStyle(VDTheme.textSecondary)
                    Text(room.platform == .oopz ? "此 Oopz 域暂无文字频道" : "该黑盒房间暂无文字频道")
                        .font(.subheadline)
                        .foregroundStyle(VDTheme.textSecondary)
                    Button {
                        Task { await store.open(room) }
                    } label: {
                        Label("重新加载", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(VDTheme.onAction)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            } else {
                ScrollViewReader { chProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(channels) { ch in
                                let active = activeID == ch.id
                                Button {
                                    replyTarget = nil
                                    Task { await store.selectTextChannel(ch, in: room) }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: ch.channelType == 2 ? "megaphone.fill" : "number")
                                            .font(.caption2.weight(.bold))
                                        Text(ch.name)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .foregroundStyle(active ? VDTheme.onAction : VDTheme.textPrimary)
                                    .background(active ? accent : VDTheme.card, in: Capsule())
                                    .overlay(Capsule().strokeBorder(active ? Color.clear : VDTheme.border))
                                }
                                .buttonStyle(.plain)
                                .id(ch.id)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: activeID) { _, newID in
                        if !newID.isEmpty {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                chProxy.scrollTo(newID, anchor: .center)
                            }
                        }
                    }
                }

                Divider().overlay(VDTheme.border)

                if let err = store.chatError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(VDTheme.danger)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(VDTheme.danger)
                            .lineLimit(2)
                        Spacer()
                        if let ch = store.activeTextChannel {
                            Button("重试") {
                                Task { await store.loadChatMessages(room: room, channel: ch) }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(VDTheme.dangerSoft)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if store.chatHasMore, let oldest = store.chatMessages.first, let ch = store.activeTextChannel {
                                Button {
                                    suppressNextAutoScroll = true
                                    Task {
                                        await store.loadChatMessages(room: room, channel: ch, beforeCursor: oldest.paginationCursor)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        if store.chatLoading {
                                            ProgressView().controlSize(.small)
                                        }
                                        Text(store.chatLoading ? "加载更早消息..." : "加载更早消息")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(accent)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(VDTheme.card.opacity(0.8), in: Capsule())
                                    .overlay(Capsule().strokeBorder(VDTheme.border))
                                }
                                .buttonStyle(.plain)
                                .disabled(store.chatLoading)
                            }

                            if store.chatLoading && store.chatMessages.isEmpty {
                                ProgressView("正在加载聊天记录...")
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 48)
                            } else if store.chatMessages.isEmpty {
                                VStack(spacing: 6) {
                                    Image(systemName: "bubble.left.and.bubble.right")
                                        .font(.title3)
                                        .foregroundStyle(VDTheme.textSecondary.opacity(0.75))
                                    Text("暂无频道消息")
                                        .font(.subheadline)
                                        .foregroundStyle(VDTheme.textSecondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 48)
                            } else {
                                ForEach(store.chatMessages) { msg in
                                    chatRow(msg)
                                        .id(msg.id)
                                }
                            }

                            Color.clear
                                .frame(height: 1)
                                .id("chat-bottom-anchor")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: store.chatMessages.last?.id, initial: true) { _, lastID in
                        guard lastID != nil else { return }
                        if suppressNextAutoScroll {
                            suppressNextAutoScroll = false
                            return
                        }
                        DispatchQueue.main.async {
                            proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
                        }
                    }
                    .onChange(of: activeID) { _, _ in
                        suppressNextAutoScroll = false
                    }
                }

                Divider().overlay(VDTheme.border)

                VStack(spacing: 6) {
                    if let reply = replyTarget {
                        HStack(spacing: 6) {
                            Image(systemName: "arrowshape.turn.up.left.fill")
                                .font(.caption2)
                                .foregroundStyle(accent)
                            Text("回复 \(reply.displayName)：\(replyPreviewText(reply))")
                                .font(.caption)
                                .foregroundStyle(VDTheme.textSecondary)
                                .lineLimit(1)
                            Spacer()
                            Button { replyTarget = nil } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(VDTheme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                    }

                    HStack(spacing: 8) {
                        TextField("发送到 #\(store.activeTextChannel?.name ?? "文字频道")", text: $draft, axis: .vertical)
                            .lineLimit(1...4)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

                        Button {
                            guard let ch = store.activeTextChannel else { return }
                            let text = draft
                            let rid = replyTarget?.replyCursor ?? ""
                            Task {
                                if await store.sendChatMessage(room: room, channel: ch, content: text, replyID: rid) {
                                    draft = ""
                                    replyTarget = nil
                                }
                            }
                        } label: {
                            Group {
                                if store.chatSending {
                                    ProgressView().controlSize(.small).tint(VDTheme.onAction)
                                } else {
                                    Image(systemName: "paperplane.fill")
                                        .font(.subheadline.weight(.semibold))
                                }
                            }
                            .foregroundStyle(VDTheme.onAction)
                            .frame(width: 40, height: 40)
                            .background(accent, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.chatSending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .background(VDTheme.card)
                .padding(.bottom, store.phase != .idle ? 68 : 0)
            }
        }
        .fullScreenCover(item: $previewItem) { item in
            VDImagePreviewSheet(item: item)
        }
        .task(id: "\(room.id)#\(channels.first?.id ?? "")") {
            if store.activeTextChannel == nil || !channels.contains(where: { $0.id == store.activeTextChannel?.id }),
               let first = channels.first {
                await store.selectTextChannel(first, in: room)
            }
        }
        .task(id: "\(room.id)/\(activeID)") {
            guard let ch = store.activeTextChannel else { return }
            if store.chatMessages.isEmpty && !store.chatLoading {
                await store.loadChatMessages(room: room, channel: ch)
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard store.activeTextChannel?.id == ch.id, store.room?.id == room.id else { return }
                await store.loadChatMessages(room: room, channel: ch, silent: true)
            }
        }
    }

    private func replyPreviewText(_ msg: ChatMessage) -> String {
        if msg.is_revoke { return "消息已撤回" }
        let trimmed = msg.msg.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let imgs = msg.imgs, !imgs.isEmpty { return msg.is_sticker == true ? "[表情]" : "[图片]" }
        if let fname = msg.file_name, !fname.isEmpty { return "[文件] \(fname)" }
        return "[附件]"
    }

    private func chatRow(_ msg: ChatMessage) -> some View {
        let isMine = !selfUserID.isEmpty && selfUserID == msg.user_id
        let timeText = formatTimestamp(msg.send_time_ms)
        return HStack(alignment: .top, spacing: 10) {
            VDAvatar(address: msg.avatar, name: msg.displayName, size: 34)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(msg.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isMine ? accent : VDTheme.textPrimary)
                        .lineLimit(1)
                    if !timeText.isEmpty {
                        Text(timeText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(VDTheme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }

                if let rmsg = msg.reply_msg, !rmsg.isEmpty {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(accent)
                            .frame(width: 2.5)
                        Text("\(msg.reply_nickname?.isEmpty == false ? msg.reply_nickname! : "引用")：\(rmsg)")
                            .font(.caption2)
                            .foregroundStyle(VDTheme.textSecondary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(VDTheme.input.opacity(0.8), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if msg.is_revoke {
                    Text("消息已撤回")
                        .font(.caption)
                        .italic()
                        .foregroundStyle(VDTheme.textSecondary)
                } else {
                    if !msg.msg.isEmpty {
                        Text(linkedAttributedText(msg.msg))
                            .font(.subheadline)
                            .foregroundStyle(VDTheme.textPrimary)
                            .tint(accent)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    if let imgs = msg.imgs, !imgs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(imgs) { img in
                                VDChatImageView(
                                    urlString: img.url,
                                    declaredWidth: img.width,
                                    declaredHeight: img.height,
                                    isSticker: msg.is_sticker == true || msg.msg_type == 7
                                ) { loaded in
                                    previewItem = VDChatImagePreviewItem(url: img.url, image: loaded)
                                }
                            }
                        }
                    }
                    if let fname = msg.file_name, !fname.isEmpty {
                        Button {
                            if let raw = msg.file_url, let url = URL(string: raw) {
                                openURL(url)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "doc.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(accent)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(fname)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(VDTheme.textPrimary)
                                        .lineLimit(1)
                                    if let sz = msg.formattedFileSize {
                                        Text(sz)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(VDTheme.textSecondary)
                                    }
                                }
                                Spacer(minLength: 4)
                                if msg.file_url != nil {
                                    Image(systemName: "arrow.up.right.square")
                                        .font(.caption)
                                        .foregroundStyle(VDTheme.textSecondary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VDTheme.border))
                        }
                        .buttonStyle(.plain)
                        .disabled(msg.file_url == nil)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(VDTheme.card.opacity(0.92), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(VDTheme.border, lineWidth: 0.7)
        )
        .contextMenu {
            if !msg.is_revoke {
                Button {
                    replyTarget = msg
                } label: {
                    Label("回复", systemImage: "arrowshape.turn.up.left")
                }
                if !msg.msg.isEmpty {
                    Button {
                        UIPasteboard.general.string = msg.msg
                        store.notice = "已复制消息"
                    } label: {
                        Label("复制文本", systemImage: "doc.on.doc")
                    }
                }
                if isMine {
                    Button(role: .destructive) {
                        Task { await store.recallChatMessage(room: room, message: msg) }
                    } label: {
                        Label("撤回消息", systemImage: "arrow.uturn.backward")
                    }
                }
            }
        }
    }
}

private struct StealthPolicyCard: View {
    @ObservedObject var store: VoiceStore
    var platform: VoicePlatform = .xhh

    var body: some View {
        VDCard(padding: 14,
               background: VDTheme.card,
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
                    if platform == .oopz {
                        Text("Oopz 优先复用本机 46h 零信令缓存；首次进入时自动取票并立即退信令直连 RTC。")
                            .font(.caption)
                            .foregroundStyle(VDTheme.textSecondary)
                    } else {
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
                    }
                } else {
                    Text(platform == .oopz
                         ? "将显式加入 Oopz 语音频道，域内成员名单与 RTC 均可见。"
                         : "将保持黑盒语音频道在线，黑盒成员名单与 RTC 均可见。")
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
        let badge = store.cacheBadge(roomID: room.room_id, channelID: channel.id, platform: room.platform)
        let scheduled = room.platform == .xhh && store.isRemoteScheduled(roomID: room.room_id, channelID: channel.id)
        let savedFav = store.favorites.contains { $0.channelID == channel.id && $0.roomID == room.id }
        let isCurrentActive = store.phase != .idle && store.channel?.id == channel.id
        let isResolving = store.resolvingChannelID == channel.id

        VDCard(padding: 14,
               background: isCurrentActive ? VDTheme.cardElevated : VDTheme.card,
               border: isCurrentActive ? VDTheme.mintBorder : VDTheme.border) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    if channel.hasPassword {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(VDTheme.amber)
                    }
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
                            bg: VDTheme.textPrimary.opacity(0.05),
                            border: VDTheme.border
                        )
                    } else if store.joinInvisible {
                        if room.platform == .oopz {
                            VDPill(
                                text: "隐身直连 · 自动退信令并缓存 46h",
                                icon: "eye.slash.fill",
                                fg: VDTheme.mint,
                                bg: VDTheme.mintSoft,
                                border: VDTheme.mintBorder
                            )
                        } else {
                            VDPill(
                                text: "暂无缓存 · 严格模式已拦截信令",
                                icon: "exclamationmark.shield.fill",
                                fg: VDTheme.amber,
                                bg: VDTheme.amberSoft,
                                border: VDTheme.amber.opacity(0.35)
                            )
                        }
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
                                    HStack(spacing: 5) {
                                        Text(member.displayName)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(VDTheme.textPrimary)
                                            .lineLimit(1)
                                        if member.micMuted {
                                            Image(systemName: "mic.slash.fill")
                                                .font(.caption2)
                                                .foregroundStyle(VDTheme.textSecondary)
                                        }
                                        if member.speakerMuted {
                                            Image(systemName: "speaker.slash.fill")
                                                .font(.caption2)
                                                .foregroundStyle(VDTheme.amber)
                                        }
                                        if member.stealth {
                                            Image(systemName: "moon.fill")
                                                .font(.caption2)
                                                .foregroundStyle(VDTheme.textSecondary)
                                        }
                                    }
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
                                            Task { await store.watchChannelMember(member) }
                                        } else {
                                            Task { await store.join(channel, watching: member.user_id) }
                                        }
                                    } label: {
                                        Label(store.joinInvisible ? "隐身观看" : "观看", systemImage: "play.tv.fill")
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .foregroundStyle(VDTheme.onAction)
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
                                ProgressView().controlSize(.small).tint(VDTheme.onAction)
                            } else {
                                Image(systemName: isCurrentActive ? "waveform" : (store.joinInvisible ? "eye.slash.fill" : "headphones"))
                                    .font(.subheadline.weight(.semibold))
                            }
                            Text(isCurrentActive ? "返回通话界面" : (isResolving ? "检查缓存..." : (store.joinInvisible ? "隐身收听" : "加入收听")))
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(VDTheme.onAction)
                        .background(
                            isCurrentActive || store.joinInvisible ? VDTheme.mint : VDTheme.accent,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!isCurrentActive && (store.phase != .idle || store.resolvingChannelID != nil))
                    .opacity(!isCurrentActive && store.phase != .idle ? 0.4 : 1)

                    if channel.count == 0 && !channel.hasPassword && badge == nil && store.phase == .idle {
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

                    if room.platform == .xhh && store.hasRemoteConfigured {
                        Button {
                            Task { await store.toggleRemoteSchedule(room: room, channel: channel) }
                        } label: {
                            Image(systemName: scheduled ? "clock.badge.checkmark.fill" : "clock")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(scheduled ? VDTheme.mint : VDTheme.textSecondary)
                                .frame(width: 42, height: 40)
                                .background(
                                    scheduled ? VDTheme.mintSoft : VDTheme.textPrimary.opacity(0.06),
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
                                    Text(accountSummaryText)
                                        .font(.caption)
                                        .foregroundStyle(VDTheme.textSecondary)
                                }
                                Spacer()
                                if store.remoteBusy {
                                    ProgressView().controlSize(.small)
                                }
                            }

                            HStack(spacing: 10) {
                                StatTile(title: "本机缓存", value: "\(store.localTickets.count)", subtitle: "黑盒 11.5h / Oopz 46h", accent: VDTheme.mint)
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
                                            HStack(spacing: 6) {
                                                Text(store.roomName(for: ticket.room_id, platform: ticket.isOopz ? .oopz : .xhh))
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(VDTheme.textPrimary)
                                                    .lineLimit(1)
                                                VDPill(
                                                    text: ticket.isOopz ? "Oopz" : "黑盒",
                                                    fg: ticket.isOopz ? VDTheme.accent : VDTheme.mint,
                                                    bg: ticket.isOopz ? VDTheme.accentSoft : VDTheme.mintSoft,
                                                    border: ticket.isOopz ? VDTheme.accent.opacity(0.35) : VDTheme.mintBorder
                                                )
                                            }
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
            .background(ThemeBackdrop())
            .navigationTitle("隐身凭据")
            .refreshable {
                await store.refreshRemoteStatus()
            }
            .task {
                await store.refreshRemoteStatus()
            }
        }
    }

    private var accountSummaryText: String {
        var parts = [String]()
        if !store.currentUserID.isEmpty { parts.append("黑盒 \(store.currentUserID)") }
        if let oopz = store.oopzAuth { parts.append("Oopz \(oopz.displayID)") }
        return parts.isEmpty ? "请先在设置中登录账号" : parts.joined(separator: " · ")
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
            .background(VDTheme.textPrimary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
            VDPill(text: "待检测", fg: VDTheme.textSecondary, bg: VDTheme.textPrimary.opacity(0.06), border: VDTheme.border)
        }
    }
}

private struct SettingsTab: View {
    @ObservedObject var store: VoiceStore
    @State private var showAdvancedCookie = false

    private var accountLocked: Bool {
        store.phase != .idle || store.loading || store.resolvingChannelID != nil || store.prefetchingChannelID != nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    NavigationLink {
                        ThemePicker()
                    } label: {
                        VDCard(padding: 16) {
                            HStack(spacing: 10) {
                                Image(systemName: "paintpalette.fill").foregroundStyle(VDTheme.mint)
                                Text("界面主题").font(.headline).foregroundStyle(VDTheme.textPrimary)
                                Spacer()
                                Text(VDTheme.current.title).foregroundStyle(VDTheme.textSecondary)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(VDTheme.textSecondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    VDCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Label("账号与登录", systemImage: "person.crop.circle.fill")
                                    .font(.headline)
                                    .foregroundStyle(VDTheme.textPrimary)
                                Spacer()
                                if !store.currentUserID.isEmpty {
                                    VDPill(
                                        text: store.didLoadRooms ? "已登录" : (store.loading ? "加载中" : "未加载"),
                                        icon: store.didLoadRooms ? "checkmark.circle.fill" : nil,
                                        fg: store.didLoadRooms ? VDTheme.mint : VDTheme.amber,
                                        bg: store.didLoadRooms ? VDTheme.mintSoft : VDTheme.amberSoft,
                                        border: store.didLoadRooms ? VDTheme.mintBorder : VDTheme.amber.opacity(0.35)
                                    )
                                }
                            }

                            if !store.currentUserID.isEmpty {
                                let displayName = store.accountProfile?.displayName ?? "小黑盒用户"
                                HStack(spacing: 12) {
                                    VDAvatar(
                                        address: store.accountProfile?.avatar,
                                        name: displayName,
                                        size: 54
                                    )
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(displayName)
                                            .font(.headline)
                                            .foregroundStyle(VDTheme.textPrimary)
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            Text("UID \(store.currentUserID)")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(VDTheme.textSecondary)
                                                .lineLimit(1)
                                            Button {
                                                UIPasteboard.general.string = store.currentUserID
                                                store.notice = "已复制 UID"
                                            } label: {
                                                Image(systemName: "doc.on.doc")
                                                    .font(.caption2)
                                                    .foregroundStyle(VDTheme.accent)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        Text(store.heyboxCredentialStatusText)
                                            .font(.caption2)
                                            .foregroundStyle(VDTheme.mint)
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(12)
                                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VDTheme.border))

                                Toggle("用本机钥匙串记住登录", isOn: $store.remember)
                                    .font(.subheadline)
                                    .disabled(store.loading || store.phase != .idle)

                                VStack(spacing: 8) {
                                    HStack(spacing: 8) {
                                        ActionChip(
                                            title: store.loading ? "加载中" : "刷新房间",
                                            icon: "arrow.clockwise",
                                            tint: VDTheme.mint
                                        ) {
                                            Task { await store.discover() }
                                        }
                                        .disabled(accountLocked)
                                        .opacity(accountLocked ? 0.5 : 1)

                                        ActionChip(
                                            title: store.heyboxRenewBusy ? "续期中..." : "续期凭据",
                                            icon: "key.radiowaves.forward.fill",
                                            tint: VDTheme.mint
                                        ) {
                                            Task { await store.renewHeyboxAccount(manual: true) }
                                        }
                                        .disabled(store.heyboxRenewBusy || store.loading)
                                        .opacity((store.heyboxRenewBusy || store.loading) ? 0.5 : 1)
                                    }

                                    HStack(spacing: 8) {
                                        ActionChip(
                                            title: "切换账号",
                                            icon: "person.2.fill",
                                            tint: VDTheme.accent
                                        ) {
                                            store.showLoginSheet = true
                                        }
                                        ActionChip(
                                            title: "退出登录",
                                            icon: "rectangle.portrait.and.arrow.right",
                                            tint: VDTheme.danger
                                        ) {
                                            store.logoutAccount()
                                        }
                                    }
                                    .disabled(accountLocked)
                                    .opacity(accountLocked ? 0.5 : 1)
                                }

                                DisclosureGroup("手动 Cookie（高级）", isExpanded: $showAdvancedCookie) {
                                    VStack(alignment: .leading, spacing: 10) {
                                        SecureField("黑盒账号 Cookie", text: $store.cookie)
                                            .autocorrectionDisabled()
                                            .textInputAutocapitalization(.never)
                                            .padding(12)
                                            .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                                            .disabled(accountLocked)
                                    }
                                    .padding(.top, 8)
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(VDTheme.textSecondary)
                            } else {
                                LoginPanelView(store: store)
                            }
                        }
                    }

                    // OOPZ Account & Login Card
                    VDCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Label("Oopz 账号与登录", systemImage: "dot.radiowaves.left.and.right")
                                    .font(.headline)
                                    .foregroundStyle(VDTheme.accent)
                                Spacer()
                                if let oopz = store.oopzAuth {
                                    VDPill(
                                        text: oopz.stealth ? "已隐身" : "在线",
                                        icon: oopz.stealth ? "moon.fill" : "checkmark.circle.fill",
                                        fg: oopz.stealth ? VDTheme.amber : VDTheme.mint,
                                        bg: oopz.stealth ? VDTheme.amberSoft : VDTheme.mintSoft,
                                        border: oopz.stealth ? VDTheme.amber.opacity(0.35) : VDTheme.mintBorder
                                    )
                                }
                            }

                            if let oopz = store.oopzAuth {
                                HStack(spacing: 12) {
                                    VDAvatar(address: oopz.avatar, name: oopz.displayName, size: 54)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(oopz.displayName)
                                            .font(.headline)
                                            .foregroundStyle(VDTheme.textPrimary)
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            Text("ID \(oopz.displayID)")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(VDTheme.textSecondary)
                                                .lineLimit(1)
                                            Button {
                                                UIPasteboard.general.string = oopz.displayID
                                                store.notice = "已复制 Oopz ID"
                                            } label: {
                                                Image(systemName: "doc.on.doc")
                                                    .font(.caption2)
                                                    .foregroundStyle(VDTheme.accent)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        Text(store.oopzCredentialStatusText)
                                            .font(.caption2)
                                            .foregroundStyle(VDTheme.accent)
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(12)
                                .background(VDTheme.input, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(VDTheme.border))

                                Toggle(isOn: Binding(
                                    get: { oopz.stealth },
                                    set: { _ in Task { await store.toggleOopzStealth() } }
                                )) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Oopz 账号全局隐身")
                                            .font(.subheadline)
                                        Text("控制 Oopz 在线状态显示（与频道零信令隐身可叠加使用）")
                                            .font(.caption2)
                                            .foregroundStyle(VDTheme.textSecondary)
                                    }
                                }
                                .disabled(store.oopzStealthBusy)

                                VStack(spacing: 8) {
                                    HStack(spacing: 8) {
                                        ActionChip(
                                            title: store.oopzLoading ? "加载中" : "刷新域",
                                            icon: "arrow.clockwise",
                                            tint: VDTheme.mint
                                        ) {
                                            Task { await store.discoverOopzAreas() }
                                        }
                                        .disabled(accountLocked || store.oopzLoading)
                                        .opacity((accountLocked || store.oopzLoading) ? 0.5 : 1)

                                        ActionChip(
                                            title: store.oopzRenewBusy ? "续期中..." : "续期凭据",
                                            icon: "key.radiowaves.forward.fill",
                                            tint: VDTheme.accent
                                        ) {
                                            Task { await store.renewOopzAccount(manual: true) }
                                        }
                                        .disabled(store.oopzRenewBusy || store.oopzLoading)
                                        .opacity((store.oopzRenewBusy || store.oopzLoading) ? 0.5 : 1)
                                    }

                                    HStack(spacing: 8) {
                                        ActionChip(
                                            title: "切换账号",
                                            icon: "person.2.fill",
                                            tint: VDTheme.accent
                                        ) {
                                            store.showOopzLoginSheet = true
                                        }
                                        ActionChip(
                                            title: "退出登录",
                                            icon: "rectangle.portrait.and.arrow.right",
                                            tint: VDTheme.danger
                                        ) {
                                            store.logoutOopz()
                                        }
                                    }
                                    .disabled(accountLocked || store.oopzLoading)
                                    .opacity((accountLocked || store.oopzLoading) ? 0.5 : 1)
                                }
                            } else {
                                Text("登录 Oopz 账号后可与小黑盒共存，支持 Agora/TRTC 语音频道、46 小时隐身凭据缓存与屏幕共享观看。")
                                    .font(.caption)
                                    .foregroundStyle(VDTheme.textSecondary)
                                Button {
                                    store.showOopzLoginSheet = true
                                } label: {
                                    Label("登录 Oopz 账号（短信 / 密码 / 扫码）", systemImage: "person.badge.plus")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 11)
                                        .foregroundStyle(VDTheme.onAction)
                                        .background(VDTheme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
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
                        HStack(spacing: 10) {
                            Image("AppLogo")
                                .resizable()
                                .scaledToFill()
                                .frame(width: 28, height: 28)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VDTheme.textPrimary.opacity(0.12), lineWidth: 0.8))
                            Text("VoiceDesk iOS")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(VDTheme.textPrimary)
                            Spacer()
                            Text("v0.8.6")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VDTheme.textSecondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, store.phase != .idle ? 84 : 24)
            }
            .background(ThemeBackdrop())
            .navigationTitle("设置")
            .task(id: store.currentUserID) {
                await store.refreshProfileIfNeeded()
                await store.refreshOopzProfileIfNeeded()
            }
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
    private enum FullscreenMode: Equatable {
        case none
        case remoteWatch
        case localCamera
    }

    @ObservedObject var store: VoiceStore

    @State private var fullscreenMode: FullscreenMode = .none
    @State private var landscapeFullscreen = true
    @State private var cameraFillScreen = false
    @State private var controlsVisible = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var confirmMic = false
    @State private var waitExpired = false
    @State private var lastExitFullscreenAt = Date.distantPast
    @State private var expandedMemberVolumeID: String?
    @State private var stagePresentationID = UUID()

    private var isFullscreen: Bool {
        guard store.phase == .listening else { return false }
        switch fullscreenMode {
        case .none: return false
        case .remoteWatch: return store.media.selected != nil
        case .localCamera: return store.localShareMode == .camera
        }
    }

    var body: some View {
        ZStack {
            standardStage
                .opacity(isFullscreen ? 0 : 1)
                .allowsHitTesting(!isFullscreen)

            if isFullscreen {
                Group {
                    switch fullscreenMode {
                    case .remoteWatch:
                        fullscreenViewer
                    case .localCamera:
                        fullscreenCameraViewer
                    case .none:
                        EmptyView()
                    }
                }
                .environment(\.colorScheme, .dark)
                .zIndex(1)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(isFullscreen)
        .persistentSystemOverlays(isFullscreen ? .hidden : .automatic)
        .alert("VoiceDesk", isPresented: Binding(
            get: { store.error != nil && store.showVoiceStage },
            set: { if !$0 { store.error = nil } }
        ), actions: { Button("好") { store.error = nil } },
           message: { Text(store.error ?? "") })
        .confirmationDialog(
            "开始黑盒屏幕共享",
            isPresented: Binding(
                get: { store.pendingStealthShareKind != nil },
                set: { if !$0 { store.pendingStealthShareKind = nil } }
            ),
            titleVisibility: .visible,
            presenting: store.pendingStealthShareKind
        ) { kind in
            Button("公开频道信令并开始共享（推荐）") {
                Task { await store.confirmStealthShare(kind: kind, upgradeSignaling: true) }
            }
            Button("仅 RTC 推送（不进频道列表）") {
                Task { await store.confirmStealthShare(kind: kind, upgradeSignaling: false) }
            }
            Button("取消", role: .cancel) { store.pendingStealthShareKind = nil }
        } message: { kind in
            let modeName = kind == .camera ? "相机共享" : "录屏共享"
            Text("当前处于隐身模式。开启「\(modeName)」时，建议公开频道信令以便黑盒官方客户端也能显示共享入口；若仅 RTC 推送，黑盒成员列表不会显示你，但 VoiceDesk 用户可观看。")
        }
        .sheet(isPresented: $store.showBroadcastSheet) {
            HeyboxBroadcastSheet(store: store)
                .preferredColorScheme(VDTheme.scheme)
        }
        .onAppear {
            AppDelegate.activeStagePresentationID = stagePresentationID
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            guard store.phase == .listening, fullscreenMode == .none else { return }
            guard Date().timeIntervalSince(lastExitFullscreenAt) > 1.0 else { return }
            let targetMode: FullscreenMode
            if store.media.selected != nil {
                targetMode = .remoteWatch
            } else if store.localShareMode == .camera && store.cameraOrientationMode != .portrait {
                targetMode = .localCamera
            } else {
                return
            }
            switch UIDevice.current.orientation {
            case .landscapeLeft:
                enterFullscreen(targetMode, preferred: .landscapeRight)
            case .landscapeRight:
                enterFullscreen(targetMode, preferred: .landscapeLeft)
            default:
                break
            }
        }
        .onChange(of: store.media.selected) { _, stream in
            if stream == nil && fullscreenMode == .remoteWatch { exitFullscreen() }
        }
        .onChange(of: store.localShareMode) { _, mode in
            if mode != .camera && fullscreenMode == .localCamera { exitFullscreen() }
        }
        .onChange(of: store.phase) { _, phase in
            if phase != .listening && fullscreenMode != .none { exitFullscreen() }
        }
        .onDisappear {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            hideControlsTask?.cancel()
            hideControlsTask = nil
            if fullscreenMode != .none {
                fullscreenMode = .none
            }
            let leavingID = stagePresentationID
            Task { @MainActor in
                guard AppDelegate.activeStagePresentationID == leavingID else { return }
                AppDelegate.activeStagePresentationID = nil
                AppDelegate.setOrientation(landscape: false, preferred: .portrait)
            }
        }
    }

    private func enterFullscreen(_ mode: FullscreenMode = .remoteWatch, preferred: UIInterfaceOrientationMask? = nil) {
        switch mode {
        case .remoteWatch:
            guard store.media.selected != nil else { return }
        case .localCamera:
            guard store.localShareMode == .camera else { return }
        case .none:
            return
        }
        let wantLandscape: Bool
        let targetMask: UIInterfaceOrientationMask
        if mode == .localCamera && store.cameraOrientationMode == .portrait && preferred == nil {
            wantLandscape = false
            targetMask = .portrait
        } else {
            wantLandscape = true
            targetMask = preferred ?? .landscapeRight
        }
        landscapeFullscreen = wantLandscape
        controlsVisible = true
        fullscreenMode = mode
        Task { @MainActor in
            await Task.yield()
            guard fullscreenMode == mode, store.phase == .listening else { return }
            if mode == .remoteWatch { guard store.media.selected != nil else { return } }
            if mode == .localCamera { guard store.localShareMode == .camera else { return } }
            AppDelegate.setOrientation(landscape: wantLandscape, preferred: targetMask)
        }
        scheduleAutoHideControls()
    }

    private func exitFullscreen() {
        hideControlsTask?.cancel()
        hideControlsTask = nil
        lastExitFullscreenAt = Date()
        controlsVisible = true
        fullscreenMode = .none
        Task { @MainActor in
            await Task.yield()
            guard fullscreenMode == .none else { return }
            AppDelegate.setOrientation(landscape: false, preferred: .portrait)
        }
    }

    private func toggleFullscreenOrientation() {
        landscapeFullscreen.toggle()
        let wantLandscape = landscapeFullscreen
        Task { @MainActor in
            await Task.yield()
            guard fullscreenMode != .none else { return }
            AppDelegate.setOrientation(landscape: wantLandscape)
        }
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
            guard fullscreenMode != .none, controlsVisible, !confirmMic else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                controlsVisible = false
            }
        }
    }

    private var fullscreenCameraViewer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreviewSurface(capturer: store.cameraCapturer, fill: cameraFillScreen) {
                toggleFullscreenControls()
            }
            .ignoresSafeArea()

            if let paused = store.sharePausedReason {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(VDTheme.amber)
                    Text(paused)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            }

            if controlsVisible {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Button { exitFullscreen() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.backward")
                                    .font(.subheadline.weight(.bold))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("相机共享中 · 输出：\(store.cameraOrientationMode.shortLabel)\(store.cameraPosition == .front ? (store.cameraMirrored ? "镜像" : "正向") : "")")
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(store.shareResolutionText ?? store.shareQuality.label)
                                        .font(.caption2.monospacedDigit())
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

                        Menu {
                            ForEach(CameraOrientationMode.allCases) { mode in
                                Button {
                                    store.setCameraOrientationMode(mode)
                                    scheduleAutoHideControls()
                                } label: {
                                    Label(mode.label, systemImage: store.cameraOrientationMode == mode ? "checkmark" : mode.icon)
                                }
                            }
                        } label: {
                            Label(store.cameraOrientationMode.shortLabel, systemImage: store.cameraOrientationMode.icon)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                        }

                        Button {
                            cameraFillScreen.toggle()
                            scheduleAutoHideControls()
                        } label: {
                            Label(cameraFillScreen ? "铺满" : "适应",
                                  systemImage: cameraFillScreen ? "rectangle.arrowtriangle.2.inward" : "aspectratio")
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

                    HStack(spacing: 14) {
                        Button {
                            store.switchShareCamera()
                            scheduleAutoHideControls()
                        } label: {
                            Image(systemName: "camera.rotate.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 48, height: 48)
                                .background(Color.white.opacity(0.14), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换前后摄像头")

                        if store.cameraPosition == .front {
                            Button {
                                store.toggleShareMirror()
                                scheduleAutoHideControls()
                            } label: {
                                Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right.fill")
                                    .font(.title3)
                                    .foregroundStyle(store.cameraMirrored ? VDTheme.mint : .white)
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.14), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("切换前置镜像")
                        } else if store.cameraTorchAvailable {
                            Button {
                                store.toggleShareTorch()
                                scheduleAutoHideControls()
                            } label: {
                                Image(systemName: store.cameraTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                    .font(.title3)
                                    .foregroundStyle(store.cameraTorchOn ? VDTheme.amber : .white)
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.14), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("补光灯")
                        }

                        micButton
                        if store.media.voiceMode == .pushToTalk && store.mic {
                            pttHoldPill
                        }
                        muteButton

                        Button {
                            Task {
                                exitFullscreen()
                                await store.stopHeyboxLocalShare()
                            }
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 48, height: 48)
                                .background(VDTheme.danger, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("停止共享")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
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

    private var fullscreenViewer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(store: store) { toggleFullscreenControls() }
                .ignoresSafeArea()

            if let status = store.media.videoStatusText {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(VDTheme.mint)
                    Text(status)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            }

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
                        let fsOopzSharers = store.joinedPlatform == .oopz
                            ? (store.channel?.members ?? []).filter { $0.sharing }
                            : []
                        let fsOopzIDs = Set(fsOopzSharers.map(\.user_id))
                        let fsDirectScreens = store.media.screens.keys.sorted().filter { id in
                            let pub = store.media.screens[id] ?? id
                            return !fsOopzIDs.contains(pub) && !id.hasPrefix("oopz-watch:")
                        }
                        if fsOopzSharers.count + fsDirectScreens.count > 1 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(fsOopzSharers, id: \.user_id) { sharer in
                                        let streamKey = "oopz-watch:\(sharer.user_id)"
                                        let active = store.media.selected == streamKey || store.media.selected == sharer.user_id
                                        Button {
                                            if !active {
                                                Task { await store.watchOopzMember(sharer) }
                                            }
                                            scheduleAutoHideControls()
                                        } label: {
                                            Text(sharer.displayName)
                                                .font(.caption.weight(.semibold))
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .foregroundStyle(active ? VDTheme.onAction : Color.white)
                                                .background(active ? VDTheme.mint : Color.white.opacity(0.16), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(store.oopzWatchBusy)
                                    }
                                    ForEach(fsDirectScreens, id: \.self) { id in
                                        let active = store.media.selected == id
                                        Button {
                                            store.selectScreen(id)
                                            scheduleAutoHideControls()
                                        } label: {
                                            Text(store.label(for: id))
                                                .font(.caption.weight(.semibold))
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .foregroundStyle(active ? VDTheme.onAction : Color.white)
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
                                store.reconnectCurrentScreen()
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
                ThemeBackdrop()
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
                                                        .background(VDTheme.textPrimary.opacity(0.08), in: Circle())
                                                }
                                                .buttonStyle(.plain)
                                            }
                                            Button { enterFullscreen() } label: {
                                                Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(VDTheme.onAction)
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .background(VDTheme.mint, in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }

                                    if store.media.selected != nil {
                                        ZStack(alignment: .bottomTrailing) {
                                            Group {
                                                if fullscreenMode != .remoteWatch {
                                                    VideoSurface(store: store) { enterFullscreen() }
                                                } else {
                                                    Color.black
                                                }
                                            }
                                            .aspectRatio(16 / 9, contentMode: .fit)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

                                            if let status = store.media.videoStatusText {
                                                HStack(spacing: 6) {
                                                    ProgressView().controlSize(.small).tint(VDTheme.mint)
                                                    Text(status)
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(.white)
                                                }
                                                .padding(.horizontal, 11)
                                                .padding(.vertical, 6)
                                                .background(.ultraThinMaterial, in: Capsule())
                                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                                                .allowsHitTesting(false)
                                            }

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
                                                store.reconnectCurrentScreen()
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

                                    if store.oopzWatchBusy {
                                        HStack(spacing: 8) {
                                            ProgressView().controlSize(.small).tint(VDTheme.accent)
                                            Text("正在获取 Oopz 屏幕共享观看凭据...")
                                                .font(.caption)
                                                .foregroundStyle(VDTheme.textSecondary)
                                        }
                                    }

                                    let oopzSharers = store.joinedPlatform == .oopz
                                        ? (store.channel?.members ?? []).filter { $0.sharing }
                                        : []
                                    if store.media.screens.isEmpty && oopzSharers.isEmpty && store.requestedPublisher == nil {
                                        Text("频道内暂无屏幕共享")
                                            .font(.caption)
                                            .foregroundStyle(VDTheme.textSecondary)
                                    } else if !store.media.screens.isEmpty || !oopzSharers.isEmpty {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: 8) {
                                                ForEach(oopzSharers, id: \.user_id) { sharer in
                                                    let streamKey = "oopz-watch:\(sharer.user_id)"
                                                    let active = store.media.selected == streamKey || store.media.selected == sharer.user_id
                                                    Button {
                                                        Task { await store.watchOopzMember(sharer) }
                                                    } label: {
                                                        Label(
                                                            (active ? "正在看 · " : "观看 · ") + sharer.displayName,
                                                            systemImage: active ? "stop.circle.fill" : "play.circle.fill"
                                                        )
                                                        .font(.caption.weight(.semibold))
                                                        .padding(.horizontal, 12)
                                                        .padding(.vertical, 8)
                                                        .foregroundStyle(active ? VDTheme.onAction : VDTheme.textPrimary)
                                                        .background(
                                                            active ? VDTheme.mint : VDTheme.textPrimary.opacity(0.08),
                                                            in: Capsule()
                                                        )
                                                    }
                                                    .buttonStyle(.plain)
                                                    .disabled(store.oopzWatchBusy)
                                                }
                                                let oopzSharerIDs = Set(oopzSharers.map(\.user_id))
                                                ForEach(store.media.screens.keys.sorted(), id: \.self) { id in
                                                    let pub = store.media.screens[id] ?? id
                                                    if !oopzSharerIDs.contains(pub) && !id.hasPrefix("oopz-watch:") {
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
                                                            .foregroundStyle(active ? VDTheme.onAction : VDTheme.textPrimary)
                                                            .background(
                                                                active ? VDTheme.mint : VDTheme.textPrimary.opacity(0.08),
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
                            }

                            // Heybox local screen sharing (Camera / ReplayKit)
                            if store.joinedPlatform == .xhh {
                                heyboxLocalShareCard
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
                                                let speaking = store.media.isUserSpeaking(userID: member.user_id, commonID: member.commonID)
                                                let memberVol = store.media.userVolume(for: member.user_id, commonID: member.commonID)
                                                let expandedVol = expandedMemberVolumeID == member.user_id
                                                VStack(alignment: .leading, spacing: 8) {
                                                    HStack(spacing: 10) {
                                                        VDAvatar(address: member.avatar, name: member.displayName, size: 32)
                                                            .overlay(
                                                                Circle()
                                                                    .strokeBorder(speaking ? VDTheme.mint : Color.clear, lineWidth: 2.5)
                                                            )
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            HStack(spacing: 5) {
                                                                Text(member.displayName)
                                                                    .font(.subheadline.weight(speaking ? .semibold : .regular))
                                                                    .foregroundStyle(speaking ? VDTheme.mint : VDTheme.textPrimary)
                                                                    .lineLimit(1)
                                                                if member.micMuted {
                                                                    Image(systemName: "mic.slash.fill")
                                                                        .font(.caption2)
                                                                        .foregroundStyle(VDTheme.textSecondary)
                                                                }
                                                                if member.speakerMuted {
                                                                    Image(systemName: "speaker.slash.fill")
                                                                        .font(.caption2)
                                                                        .foregroundStyle(VDTheme.amber)
                                                                }
                                                                if member.stealth {
                                                                    Image(systemName: "moon.fill")
                                                                        .font(.caption2)
                                                                        .foregroundStyle(VDTheme.textSecondary)
                                                                }
                                                            }
                                                            if Int(memberVol) != 100 {
                                                                Text(memberVol <= 0 ? "已单独静音" : "独立音量 \(Int(memberVol))%")
                                                                    .font(.caption2.monospacedDigit())
                                                                    .foregroundStyle(memberVol <= 0 ? VDTheme.amber : VDTheme.accent)
                                                            }
                                                        }
                                                        Spacer()
                                                        if speaking {
                                                            VDPill(text: "说话中", icon: "waveform",
                                                                   fg: VDTheme.mint, bg: VDTheme.mintSoft, border: VDTheme.mintBorder)
                                                        }
                                                        if member.sharing {
                                                            Button {
                                                                Task { await store.watchChannelMember(member) }
                                                            } label: {
                                                                VDPill(text: "看共享", icon: "play.tv",
                                                                       fg: VDTheme.accent, bg: VDTheme.accentSoft, border: VDTheme.accent.opacity(0.35))
                                                            }
                                                            .buttonStyle(.plain)
                                                        }
                                                        Button {
                                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                                expandedMemberVolumeID = expandedVol ? nil : member.user_id
                                                            }
                                                        } label: {
                                                            Image(systemName: memberVol <= 0 ? "speaker.slash.fill" : "slider.horizontal.3")
                                                                .font(.caption.weight(.semibold))
                                                                .foregroundStyle(memberVol <= 0 ? VDTheme.amber : (expandedVol ? VDTheme.mint : VDTheme.textSecondary))
                                                                .frame(width: 28, height: 28)
                                                                .background(VDTheme.textPrimary.opacity(0.06), in: Circle())
                                                        }
                                                        .buttonStyle(.plain)
                                                    }
                                                    if expandedVol {
                                                        HStack(spacing: 8) {
                                                            Button {
                                                                store.media.setUserVolume(userID: member.user_id, commonID: member.commonID, value: memberVol <= 0 ? 100 : 0)
                                                            } label: {
                                                                Image(systemName: memberVol <= 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                                                    .font(.caption)
                                                                    .foregroundStyle(memberVol <= 0 ? VDTheme.amber : VDTheme.mint)
                                                                    .frame(width: 24)
                                                            }
                                                            .buttonStyle(.plain)
                                                            Slider(
                                                                value: Binding(
                                                                    get: { store.media.userVolume(for: member.user_id, commonID: member.commonID) },
                                                                    set: { store.media.setUserVolume(userID: member.user_id, commonID: member.commonID, value: $0) }
                                                                ),
                                                                in: 0...200,
                                                                step: 5
                                                            )
                                                            .tint(VDTheme.accent)
                                                            Text("\(Int(memberVol))%")
                                                                .font(.caption2.monospacedDigit())
                                                                .foregroundStyle(VDTheme.textPrimary)
                                                                .frame(width: 38, alignment: .trailing)
                                                        }
                                                        .padding(.leading, 42)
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
                if store.phase == .listening && fullscreenMode == .none {
                    callDock
                }
            }
        }
    }

    private var heyboxLocalShareCard: some View {
        VDCard(padding: 14,
               background: store.localShareMode != .none ? VDTheme.accentSoft.opacity(0.45) : VDTheme.card,
               border: store.localShareMode != .none ? VDTheme.accent.opacity(0.45) : VDTheme.border) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("我的共享", systemImage: store.localShareMode == .camera ? "video.fill" : "rectangle.inset.filled.badge.record")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(VDTheme.textPrimary)
                    Spacer()
                    if store.localShareMode != .none {
                        VDPill(
                            text: (store.localShareMode == .camera ? "相机" : "录屏") +
                                (store.shareResolutionText.map { " · \($0)" } ?? ""),
                            icon: "dot.radiowaves.left.and.right",
                            fg: VDTheme.mint,
                            bg: VDTheme.mintSoft,
                            border: VDTheme.mintBorder
                        )
                    } else {
                        Menu {
                            ForEach(HeyboxShareQuality.allCases) { q in
                                Button {
                                    store.setShareQuality(q)
                                } label: {
                                    Label(q.label, systemImage: store.shareQuality == q ? "checkmark" : "dial.medium")
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(store.shareQuality.label)
                                    .font(.caption.weight(.semibold))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2)
                            }
                            .foregroundStyle(VDTheme.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(VDTheme.accentSoft, in: Capsule())
                        }
                    }
                }

                if store.localShareMode != .none, let telemetry = store.media.localScreenTelemetry {
                    HStack(alignment: .center, spacing: 6) {
                        Circle()
                            .fill(store.media.localScreenSendingActive ? VDTheme.mint : VDTheme.amber)
                            .frame(width: 7, height: 7)
                        Text(telemetry)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(VDTheme.textPrimary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VDTheme.textPrimary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                switch store.localShareMode {
                case .none:
                    HStack(spacing: 10) {
                        Button {
                            store.requestHeyboxLocalShare(.camera)
                        } label: {
                            HStack(spacing: 6) {
                                if store.shareBusy {
                                    ProgressView().controlSize(.small).tint(VDTheme.onAction)
                                } else {
                                    Image(systemName: "camera.fill")
                                }
                                Text("相机共享")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(VDTheme.onAction)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(VDTheme.mint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.shareBusy)

                        Button {
                            store.requestHeyboxLocalShare(.screen)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "record.circle")
                                Text("录屏共享")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(VDTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(VDTheme.textPrimary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.shareBusy)
                    }

                    Text("支持前后摄像头与系统录屏共享，横竖屏切换时自动适配输出画面方向。")
                        .font(.caption)
                        .foregroundStyle(VDTheme.textSecondary)

                case .camera:
                    ZStack(alignment: .bottomTrailing) {
                        Group {
                            if fullscreenMode != .localCamera {
                                CameraPreviewSurface(capturer: store.cameraCapturer, fill: false) {
                                    enterFullscreen(.localCamera)
                                }
                            } else {
                                Color.black
                            }
                        }
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VDTheme.border))

                        if let paused = store.sharePausedReason {
                            HStack(spacing: 6) {
                                Image(systemName: "pause.circle.fill")
                                    .foregroundStyle(VDTheme.amber)
                                Text(paused)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            .allowsHitTesting(false)
                        }

                        Button { enterFullscreen(.localCamera) } label: {
                            Label("全屏预览", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(10)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ActionChip(
                                title: store.cameraPosition == .back ? "切前置" : "切后置",
                                icon: "camera.rotate.fill",
                                tint: VDTheme.accent
                            ) {
                                store.switchShareCamera()
                            }

                            Menu {
                                ForEach(CameraOrientationMode.allCases) { mode in
                                    Button {
                                        store.setCameraOrientationMode(mode)
                                    } label: {
                                        Label(mode.label, systemImage: store.cameraOrientationMode == mode ? "checkmark" : mode.icon)
                                    }
                                }
                            } label: {
                                Label(store.cameraOrientationMode.shortLabel, systemImage: store.cameraOrientationMode.icon)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(VDTheme.textPrimary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(VDTheme.textPrimary.opacity(0.08), in: Capsule())
                            }

                            if store.cameraPosition == .front {
                                ActionChip(
                                    title: store.cameraMirrored ? "已镜像" : "不镜像",
                                    icon: "arrow.left.and.right.righttriangle.left.righttriangle.right.fill",
                                    tint: store.cameraMirrored ? VDTheme.mint : VDTheme.textSecondary
                                ) {
                                    store.toggleShareMirror()
                                }
                            } else if store.cameraTorchAvailable {
                                ActionChip(
                                    title: store.cameraTorchOn ? "关补光" : "补光灯",
                                    icon: store.cameraTorchOn ? "flashlight.on.fill" : "flashlight.off.fill",
                                    tint: store.cameraTorchOn ? VDTheme.amber : VDTheme.textSecondary
                                ) {
                                    store.toggleShareTorch()
                                }
                            }

                            Menu {
                                ForEach(HeyboxShareQuality.allCases) { q in
                                    Button {
                                        store.setShareQuality(q)
                                    } label: {
                                        Label(q.label, systemImage: store.shareQuality == q ? "checkmark" : "dial.medium")
                                    }
                                }
                            } label: {
                                Label(store.shareQuality.label, systemImage: "slider.horizontal.3")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(VDTheme.textPrimary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(VDTheme.textPrimary.opacity(0.08), in: Capsule())
                            }

                            ActionChip(title: "停止共享", icon: "stop.circle.fill", tint: VDTheme.danger) {
                                Task { await store.stopHeyboxLocalShare() }
                            }
                        }
                    }

                case .screen:
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(VDTheme.mintSoft)
                                .frame(width: 40, height: 40)
                            Image(systemName: "record.circle.fill")
                                .font(.title3)
                                .foregroundStyle(VDTheme.mint)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在共享系统屏幕")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(VDTheme.textPrimary)
                            Text("切到游戏或其他应用并旋转横竖屏时会自动适配方向")
                                .font(.caption)
                                .foregroundStyle(VDTheme.textSecondary)
                        }
                        Spacer()
                    }

                    Toggle("共享应用声音", isOn: Binding(
                        get: { store.shareAudioEnabled },
                        set: { store.setShareAudioEnabled($0) }
                    ))
                    .font(.subheadline)

                    HStack(spacing: 10) {
                        Menu {
                            ForEach(HeyboxShareQuality.allCases) { q in
                                Button {
                                    store.setShareQuality(q)
                                } label: {
                                    Label(q.label, systemImage: store.shareQuality == q ? "checkmark" : "dial.medium")
                                }
                            }
                        } label: {
                            Label("画质 · \(store.shareQuality.label)", systemImage: "dial.medium")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.textPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(VDTheme.textPrimary.opacity(0.08), in: Capsule())
                        }
                        Spacer()
                        ActionChip(title: "停止录屏", icon: "stop.circle.fill", tint: VDTheme.danger) {
                            Task { await store.stopHeyboxLocalShare() }
                        }
                    }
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
        .foregroundStyle(active ? VDTheme.onAction : VDTheme.textPrimary)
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
                .foregroundStyle(isLiveTx ? VDTheme.onAction : (isGated ? VDTheme.amber : VDTheme.textPrimary))
                .frame(width: 52, height: 52)
                .background(
                    isLiveTx ? VDTheme.mint : (isGated ? VDTheme.amberSoft : VDTheme.textPrimary.opacity(0.10)),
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
            let platName = store.joinedPlatform == .oopz ? "Oopz" : "黑盒"
            Text(store.signalingInChannel
                 ? "开麦后，RTC 其他成员也能看到你并听到声音。"
                 : "频道内成员将能听到你的声音并在 RTC 中看到你；\(platName)频道成员列表仍不会显示你。")
        }
    }

    private var muteButton: some View {
        Button {
            store.togglePlayback()
        } label: {
            Image(systemName: store.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(store.muted ? VDTheme.onAction : VDTheme.textPrimary)
                .frame(width: 52, height: 52)
                .background(store.muted ? VDTheme.amber : VDTheme.textPrimary.opacity(0.10), in: Circle())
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
                        meter: media.meter,
                        thresholdDB: media.gateThresholdDB,
                        showGate: media.voiceMode == .freeTalk && media.voiceGateEnabled,
                        micActive: store.mic,
                        transmitting: media.transmitting
                    )
                }

                let showXhhAudio = !showLiveMeter || store.joinedPlatform == .xhh
                let showOopzAudio = !showLiveMeter || store.joinedPlatform == .oopz

                if showXhhAudio {
                    // Heybox VolcEngineRTC ANS Noise Suppression picker
                    VStack(alignment: .leading, spacing: 6) {
                        Text("小黑盒 AI 降噪档位（Volc ANS）")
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
                                        .foregroundStyle(selected ? VDTheme.onAction : VDTheme.textPrimary)
                                        .background(selected ? VDTheme.mint : VDTheme.textPrimary.opacity(0.06),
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
                }

                if showXhhAudio && showOopzAudio {
                    Divider().overlay(VDTheme.border)
                }

                if showOopzAudio {
                    // Oopz dedicated audio processing (mirrors Oopz desktop Agora/TRTC stack)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.accent)
                            Text("Oopz 音频处理（Agora / TRTC）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VDTheme.accent)
                        }

                        Toggle(isOn: Binding(
                            get: { media.oopzAiNoiseEnabled },
                            set: { media.setOopzAiNoiseEnabled($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("AI 智能降噪")
                                    .font(.subheadline.weight(.medium))
                                Text("采用 Oopz 同款 AINS / BGNS 降噪管线，过滤键盘声与环境杂音")
                                    .font(.caption2)
                                    .foregroundStyle(VDTheme.textSecondary)
                            }
                        }

                        if media.oopzAiNoiseEnabled {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("降噪模型")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(VDTheme.textSecondary)
                                HStack(spacing: 6) {
                                    ForEach(OopzNoiseModel.allCases) { model in
                                        let selected = media.oopzNoiseModel == model
                                        Button {
                                            media.setOopzNoiseModel(model)
                                        } label: {
                                            Text(model.label)
                                                .font(.caption.weight(.semibold))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 7)
                                                .foregroundStyle(selected ? VDTheme.onAction : VDTheme.textPrimary)
                                                .background(selected ? VDTheme.accent : VDTheme.textPrimary.opacity(0.06),
                                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                        .strokeBorder(selected ? VDTheme.accent : VDTheme.border, lineWidth: 0.8)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                Text(media.oopzNoiseModel.summary)
                                    .font(.caption2)
                                    .foregroundStyle(VDTheme.textSecondary)
                            }
                        }

                        Toggle(isOn: Binding(
                            get: { media.oopzAecEnabled },
                            set: { media.setOopzAecEnabled($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("回声消除（AEC）")
                                    .font(.subheadline.weight(.medium))
                                Text("消除扬声器外放回传，保持语音清晰干净")
                                    .font(.caption2)
                                    .foregroundStyle(VDTheme.textSecondary)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("麦克风自动增益（AGC）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(VDTheme.textSecondary)
                            HStack(spacing: 6) {
                                ForEach(OopzAgcMode.allCases) { mode in
                                    let selected = media.oopzAgcMode == mode
                                    Button {
                                        media.setOopzAgcMode(mode)
                                    } label: {
                                        Text(mode.label)
                                            .font(.caption.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 7)
                                            .foregroundStyle(selected ? VDTheme.onAction : VDTheme.textPrimary)
                                            .background(selected ? VDTheme.accent : VDTheme.textPrimary.opacity(0.06),
                                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .strokeBorder(selected ? VDTheme.accent : VDTheme.border, lineWidth: 0.8)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Oopz 语音音质")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(VDTheme.textSecondary)
                            HStack(spacing: 6) {
                                ForEach(OopzAudioQuality.allCases) { q in
                                    let selected = media.oopzAudioQuality == q
                                    Button {
                                        media.setOopzAudioQuality(q)
                                    } label: {
                                        Text(q.label)
                                            .font(.caption.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 7)
                                            .foregroundStyle(selected ? VDTheme.onAction : VDTheme.textPrimary)
                                            .background(selected ? VDTheme.accent : VDTheme.textPrimary.opacity(0.06),
                                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .strokeBorder(selected ? VDTheme.accent : VDTheme.border, lineWidth: 0.8)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                Divider().overlay(VDTheme.border)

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
                                    .foregroundStyle(selected ? VDTheme.onAction : VDTheme.textPrimary)
                                    .background(selected ? VDTheme.accent : VDTheme.textPrimary.opacity(0.06),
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
            VDPill(text: "未开麦", fg: VDTheme.textSecondary, bg: VDTheme.textPrimary.opacity(0.06), border: VDTheme.border)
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
    @ObservedObject var meter: MicMeter
    let thresholdDB: Double
    let showGate: Bool
    let micActive: Bool
    let transmitting: Bool

    private var levelDB: Int {
        micActive ? meter.levelDB : -100
    }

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
                        .fill(transmitting ? VDTheme.mint : (micActive ? VDTheme.amber : VDTheme.textPrimary.opacity(0.15)))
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

private struct HeyboxBroadcastSheet: View {
    @ObservedObject var store: VoiceStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                ThemeBackdrop()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VDCard(padding: 16) {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack(spacing: 10) {
                                    ZStack {
                                        Circle()
                                            .fill(VDTheme.mintSoft)
                                            .frame(width: 42, height: 42)
                                        Image(systemName: "record.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(VDTheme.mint)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("系统录屏共享（黑盒）")
                                            .font(.headline)
                                            .foregroundStyle(VDTheme.textPrimary)
                                        Text("可跨应用共享游戏与全屏视频，自动跟随横竖屏旋转")
                                            .font(.caption)
                                            .foregroundStyle(VDTheme.textSecondary)
                                    }
                                }

                                Divider().overlay(VDTheme.border)

                                VStack(alignment: .leading, spacing: 8) {
                                    Text("共享画质")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(VDTheme.textSecondary)
                                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                                        ForEach(HeyboxShareQuality.allCases) { q in
                                            let active = store.shareQuality == q
                                            Button {
                                                store.setShareQuality(q)
                                            } label: {
                                                Text(q.label)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(active ? VDTheme.onAction : VDTheme.textPrimary)
                                                    .frame(maxWidth: .infinity)
                                                    .padding(.vertical, 9)
                                                    .background(active ? VDTheme.mint : VDTheme.input, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(active ? VDTheme.mint : VDTheme.border))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }

                                Toggle("共享应用声音", isOn: Binding(
                                    get: { store.shareAudioEnabled },
                                    set: { store.setShareAudioEnabled($0) }
                                ))
                                .font(.subheadline)
                            }
                        }

                        VDCard(padding: 16) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("点击下方按钮后，在系统弹窗中确认已选中「VoiceDesk 录屏共享」，再点击「开始直播」。")
                                    .font(.caption)
                                    .foregroundStyle(VDTheme.textSecondary)

                                ZStack {
                                    HStack(spacing: 8) {
                                        Image(systemName: "record.circle.fill")
                                            .font(.headline)
                                        Text("点击选择系统录屏并开始")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    .foregroundStyle(VDTheme.onAction)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .background(VDTheme.mint, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .allowsHitTesting(false)

                                    SystemBroadcastPickerTrigger {
                                        store.refreshPendingBroadcastWindow()
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 48)
                                }

                                Text("提示：开始后可切换至任意 App 或横屏游戏；如需停止，可回到本页点击「停止录屏」或点击系统顶部红色录屏状态栏。")
                                    .font(.caption2)
                                    .foregroundStyle(VDTheme.textSecondary)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("录屏共享")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onDisappear {
                store.cancelPendingBroadcastSheetIfNotConnected()
            }
        }
        .presentationDetents([.medium, .large])
    }
}
