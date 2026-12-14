import SwiftUI
import AVKit

@main
struct VoiceDeskApp: App {
    @StateObject private var store = VoiceStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RoomBrowser(store: store)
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
                    get: { store.error != nil },
                    set: { if !$0 { store.error = nil } }
                ), actions: { Button("好") { store.error = nil } },
                   message: { Text(store.error ?? "") })
                .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { _ in
                    Task { await store.leave() }
                }
        }
    }
}

private struct RoomBrowser: View {
    @ObservedObject var store: VoiceStore
    @State private var visibility: NavigationSplitViewVisibility = .all
    @State private var column: NavigationSplitViewColumn = .sidebar

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility, preferredCompactColumn: $column) {
            List {
                Section("账号") {
                    SecureField("黑盒账号 Cookie", text: $store.cookie)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .disabled(store.phase != .idle || store.loading)
                    Toggle("用钥匙串记住登录", isOn: $store.remember)
                        .disabled(store.loading || store.phase != .idle)
                    Button("加载房间") { Task { await store.discover() } }
                        .disabled(store.cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  store.loading || store.phase != .idle)
                }
                if let channel = store.channel, store.phase != .idle {
                    Button { column = .detail } label: {
                        Label(channel.name, systemImage: "headphones")
                    }
                }
                Section("远端 RTC 凭据") {
                    TextField("HTTPS 服务器地址（选填）", text: $store.remoteURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("API Key", text: $store.apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }.disabled(store.phase != .idle)
                if !store.favorites.isEmpty {
                    Section("收藏 · 点击加入收听") {
                        ForEach(store.favorites) { favorite in
                            if let room = store.rooms.first(where: { $0.id == favorite.roomID }) {
                                Button {
                                    column = .detail
                                    Task { await store.openFavorite(favorite) }
                                } label: {
                                    Label(favorite.name + " · " + room.name, systemImage: "star.fill")
                                }
                            }
                        }
                    }.disabled(store.loading || store.phase != .idle)
                }
                Section("我的房间") {
                    if store.didLoadRooms && store.rooms.isEmpty {
                        Text("账号中暂无房间").foregroundStyle(.secondary)
                    }
                    ForEach(store.rooms) { room in
                        Button {
                            column = .detail
                            Task { await store.open(room) }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Avatar(address: room.avatar, name: room.name)
                                    Text(room.name)
                                    Spacer()
                                    if let count = room.count {
                                        Occupancy(count: count)
                                    }
                                }
                                if let members = room.members, !members.isEmpty {
                                    HStack(spacing: 4) {
                                        ForEach(members.prefix(3), id: \.user_id) { member in
                                            Avatar(address: member.avatar, name: member.displayName, size: 22)
                                        }
                                        Text(members.map(\.displayName).joined(separator: "、"))
                                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                            }
                        }
                    }
                    .disabled(store.loading || store.phase != .idle)
                }
                if store.loading { ProgressView() }
            }
            .navigationTitle("VoiceDesk")
            .refreshable {
                if store.didLoadRooms { await store.discover() }
            }
        } detail: {
            if store.phase != .idle {
                SessionView(store: store)
            } else if let room = store.room {
                List {
                    Section {
                        Toggle("在 RTC 中隐藏身份", isOn: $store.joinInvisible)
                    } footer: {
                        Text("浏览名单无需加入语音。加入收听或观看共享后，黑盒频道成员仍能看到你。开启麦克风会同时公开 RTC 身份。")
                    }
                    Section("语音频道") {
                        if store.rosterStale { Text("刷新失败，显示上次名单").foregroundStyle(.secondary) }
                        if store.loading { ProgressView() }
                        else if store.channels.isEmpty { Text("暂无语音频道").foregroundStyle(.secondary) }
                        ForEach(store.channels) { channel in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(channel.name).font(.headline)
                                    Spacer()
                                    Occupancy(count: channel.count)
                                    let saved = store.favorites.contains { $0.channelID == channel.id && $0.roomID == room.id }
                                    Button(saved ? "取消收藏" : "收藏", systemImage: saved ? "star.fill" : "star") {
                                        store.toggleFavorite(channel)
                                    }.buttonStyle(.borderless).labelStyle(.iconOnly)
                                }
                                MemberList(channel: channel) { member in
                                    Task { await store.join(channel, watching: member.user_id) }
                                }
                                Button("加入收听", systemImage: "headphones") {
                                    Task { await store.join(channel) }
                                }.buttonStyle(.bordered)
                            }.padding(.vertical, 5)
                        }
                    }
                }
                .refreshable { await store.open(room) }
                .navigationTitle(room.name)
                .toolbar {
                    Button("刷新", systemImage: "arrow.clockwise") { Task { await store.open(room) } }
                        .disabled(store.loading)
                }
            } else {
                ContentUnavailableView("选择房间", systemImage: "headphones",
                                       description: Text("输入账号 Cookie 并加载房间。"))
            }
        }
    }
}

private struct Avatar: View {
    let address: String?
    let name: String
    var size: CGFloat = 34

    var body: some View {
        AsyncImage(url: address.flatMap(URL.init(string:))) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Color.accentColor.opacity(0.14)
                    Text(String(name.prefix(1))).font(.system(size: size * 0.45, weight: .medium))
                }
            }
        }
        .frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
    }
}

private struct Occupancy: View {
    let count: Int
    var body: some View {
        Label(count == 0 ? "无人" : "\(count) 人", systemImage: count == 0 ? "person" : "person.2.fill")
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(count == 0 ? Color.secondary : Color.green)
    }
}

private struct MemberList: View {
    let channel: VoiceChannel
    var watch: ((VoiceChannel.Member) -> Void)? = nil

    var body: some View {
        let members = channel.members ?? []
        ForEach(members, id: \.user_id) { member in
            HStack {
                Avatar(address: member.avatar, name: member.displayName)
                Text(member.displayName)
                    .font(.subheadline)
                Spacer()
                if member.sharing, let watch {
                    Button("加入观看", systemImage: "rectangle.on.rectangle") { watch(member) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
            }
        }
        if channel.count > members.count {
            Text("另有 \(channel.count - members.count) 人未提供昵称")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct AudioOutputPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        AVRoutePickerView()
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

private struct SessionView: View {
    @ObservedObject var store: VoiceStore

    @State private var expanded = false
    @State private var controlsVisible = true
    @State private var confirmMic = false
    @State private var waitExpired = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if store.phase == .listening {
                    HStack {
                        Label(store.mic ? "麦克风已开" : "麦克风已关", systemImage: store.mic ? "mic.fill" : "mic.slash")
                            .foregroundStyle(store.mic ? Color.green : Color.secondary)
                        Spacer()
                        AudioOutputPicker().frame(width: 44, height: 44).accessibilityLabel("音频输出")
                    }
                    Label(store.invisible ? "黑盒可见 · RTC 隐藏" : "黑盒和 RTC 均可见", systemImage: "person.wave.2")
                        .foregroundStyle(.secondary)
                    if let selected = store.media.selected {
                        if AVPictureInPictureController.isPictureInPictureSupported() {
                            Button("画中画", systemImage: "pip") { store.picture.toggle() }
                        }
                        if !expanded {
                            VideoSurface(store: store)
                                .aspectRatio(16 / 9, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        Button("全屏观看 · " + store.label(for: selected), systemImage: "arrow.up.left.and.arrow.down.right") {
                            controlsVisible = true
                            expanded = true
                        }
                    }
                    if let publisher = store.requestedPublisher {
                        HStack {
                            if waitExpired {
                                Text("尚未收到共享，请确认对方仍在共享")
                            } else {
                                ProgressView()
                                Text("等待共享画面")
                            }
                            Spacer()
                            Button("取消等待") { store.selectScreen(nil) }
                        }
                        .task(id: publisher) {
                            waitExpired = false
                            do { try await Task.sleep(for: .seconds(15)) } catch { return }
                            waitExpired = true
                        }
                    }
                    GroupBox("屏幕共享") {
                        VStack(alignment: .leading, spacing: 12) {
                            if store.media.screens.isEmpty && store.requestedPublisher == nil {
                                Text("频道内暂无屏幕共享").foregroundStyle(.secondary)
                            }
                            ForEach(store.media.screens.keys.sorted(), id: \.self) { id in
                                Button {
                                    store.selectScreen(store.media.selected == id ? nil : id)
                                } label: {
                                    Label((store.media.selected == id ? "停止观看 · " : "观看 · ") + store.label(for: id), systemImage:
                                            store.media.selected == id ? "stop.circle.fill" : "play.circle")
                                }
                            }
                            if store.media.selected != nil {
                                Toggle("共享声音", isOn: sharedSound)
                                Button("重新订阅画面", systemImage: "arrow.clockwise") {
                                    store.selectScreen(store.media.selected)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                    }
                    GroupBox("播放音量") {
                        volumeSlider(screen: false)
                        volumeSlider(screen: true)
                    }
                    if let channel = store.channel {
                        GroupBox("频道名单 · \(channel.count) 人") {
                            VStack(alignment: .leading, spacing: 8) {
                                if store.rosterStale { Text("上次刷新失败").font(.caption) }
                                MemberList(channel: channel)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let source = store.tokenSource {
                        Text("RTC 凭据 · " + source).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView(store.reconnecting ? "正在重新连接" : store.phase == .leaving ? "正在离开频道" : "正在连接频道")
                    if store.phase == .connecting {
                        Button("取消连接", role: .cancel) { Task { await store.leave() } }
                    }
                }
            }.padding().frame(maxWidth: 850, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom) {
            if store.phase == .listening {
                HStack {
                    if !expanded { audioButtons }
                    Button("离开", systemImage: "phone.down.fill", role: .destructive) {
                        Task { await store.leave() }
                    }.buttonStyle(.bordered)
                }
                .labelStyle(.iconOnly).controlSize(.large)
                .frame(maxWidth: .infinity).padding(.vertical, 8).background(.regularMaterial)
            }
        }
        .navigationTitle(store.channel?.name ?? "语音频道")
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            guard store.media.selected != nil else { return }
            if UIDevice.current.orientation.isLandscape {
                controlsVisible = true
                expanded = true
            } else if UIDevice.current.orientation.isPortrait { expanded = false }
        }
        .onChange(of: store.media.selected) { _, stream in
            if stream == nil { expanded = false }
        }
        .fullScreenCover(isPresented: $expanded) {
            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()
                VideoSurface(store: store) { controlsVisible.toggle() }.ignoresSafeArea()
                if controlsVisible {
                    HStack {
                        audioButtons
                        Toggle("共享声音", systemImage: "hifispeaker.fill", isOn: sharedSound)
                            .toggleStyle(.button)
                        Button("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") {
                            expanded = false
                        }.buttonStyle(.bordered)
                    }
                    .labelStyle(.iconOnly).controlSize(.large)
                    .padding(10).background(.regularMaterial, in: Capsule()).padding(.bottom)
                }
            }
            .preferredColorScheme(.dark)
            .onChange(of: store.error) { _, message in
                if message != nil { expanded = false }
            }
        }
    }

    private func volumeSlider(screen: Bool) -> some View {
        let value = Binding<Double>(get: { store.media.volume(screen: screen) },
                                    set: { store.media.changeVolume(screen: screen, value: $0) })
        return HStack {
            Text(screen ? "共享" : "语音")
            Slider(value: value, in: 0...100, step: 1)
                .accessibilityLabel(screen ? "共享音量" : "语音音量")
            Text("\(Int(value.wrappedValue))%").monospacedDigit().frame(width: 52)
        }
    }

    private var sharedSound: Binding<Bool> {
        Binding(get: { store.media.sharedSound }, set: { enabled in
            store.media.sharedSound = enabled
            store.media.syncAudio()
            store.objectWillChange.send()
        })
    }

    @ViewBuilder private var audioButtons: some View {
        Button {
            if store.invisible && !store.mic {
                confirmMic = true
            } else {
                Task { await store.toggleMic() }
            }
        } label: {
            Label(store.mic ? "关闭麦克风" : (store.invisible ? "转为可见并开麦" : "打开麦克风"),
                  systemImage: store.mic ? "mic.fill" : "mic.slash")
        }.buttonStyle(.borderedProminent).disabled(store.micPending)
        .confirmationDialog("开麦后，RTC 其他成员也能看到你", isPresented: $confirmMic, titleVisibility: .visible) {
            Button("转为可见并开麦") { Task { await store.toggleMic() } }
            Button("取消", role: .cancel) {}
        }
        Button {
            store.togglePlayback()
        } label: {
            Label(store.muted ? "恢复收听" : "静音收听",
                  systemImage: store.muted ? "speaker.slash" : "speaker.wave.2")
        }.buttonStyle(.bordered)
    }
}
