import SwiftUI

@main
struct VoiceDeskApp: App {
    @StateObject private var store = VoiceStore()

    var body: some Scene {
        WindowGroup {
            RoomBrowser(store: store)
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
                Section("我的房间") {
                    if store.didLoadRooms && store.rooms.isEmpty {
                        Text("账号中暂无房间").foregroundStyle(.secondary)
                    }
                    ForEach(store.rooms) { room in
                        Button(room.name) {
                            column = .detail
                            Task { await store.open(room) }
                        }
                    }
                    .disabled(store.loading || store.phase != .idle)
                }
                if store.loading { ProgressView() }
            }
            .navigationTitle("VoiceDesk")
        } detail: {
            if store.phase != .idle {
                SessionView(store: store)
            } else if let room = store.room {
                List {
                    Section {
                        Toggle("以 RTC 隐身听众进入", isOn: $store.joinInvisible)
                    } footer: {
                        Text("黑盒频道保留入房状态。隐身听众开麦时会切换为 RTC 可见成员。")
                    }
                    Section("语音频道") {
                        if store.loading { ProgressView() }
                        else if store.channels.isEmpty { Text("暂无语音频道").foregroundStyle(.secondary) }
                        ForEach(store.channels) { channel in
                            Button {
                                Task { await store.join(channel) }
                            } label: {
                                HStack {
                                    Label(channel.name, systemImage: "waveform")
                                    Spacer()
                                    Text("\(channel.count) 人").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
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

private struct VideoSurface: UIViewRepresentable {
    let surface: UIView
    func makeUIView(context: Context) -> UIView { surface }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

private struct SessionView: View {
    @ObservedObject var store: VoiceStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if store.phase == .listening {
                    if let source = store.tokenSource { Text("RTC 凭据 · " + source).foregroundStyle(.secondary) }
                    Label(store.invisible ? "RTC 隐身听众" : "RTC 可见成员", systemImage: "person.wave.2")
                        .foregroundStyle(.secondary)
                    if store.media.selected != nil {
                        VideoSurface(surface: store.media.surface)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    GroupBox("屏幕共享") {
                        VStack(alignment: .leading, spacing: 12) {
                            if store.media.screens.isEmpty {
                                Text("频道内暂无屏幕共享").foregroundStyle(.secondary)
                            }
                            ForEach(store.media.screens.keys.sorted(), id: \.self) { id in
                                Button {
                                    store.media.select(store.media.selected == id ? nil : id)
                                } label: {
                                    Label(store.label(for: id), systemImage:
                                            store.media.selected == id ? "stop.circle.fill" : "play.circle")
                                }
                            }
                            if store.media.selected != nil {
                                Toggle("共享声音", isOn: Binding(
                                    get: { store.media.sharedSound },
                                    set: {
                                        store.media.sharedSound = $0
                                        store.media.syncAudio()
                                        store.objectWillChange.send()
                                    }))
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { audioButtons }
                        VStack(alignment: .leading) { audioButtons }
                    }
                    Button("离开频道", role: .destructive) { Task { await store.leave() } }
                        .buttonStyle(.bordered)
                } else {
                    ProgressView(store.phase == .leaving ? "正在离开频道" : "正在连接频道")
                    if store.phase == .connecting {
                        Button("取消连接", role: .cancel) { Task { await store.leave() } }
                    }
                }
            }.padding().frame(maxWidth: 850, alignment: .leading)
        }
        .navigationTitle(store.channel?.name ?? "语音频道")
    }

    @ViewBuilder private var audioButtons: some View {
        Button {
            Task { await store.toggleMic() }
        } label: {
            Label(store.mic ? "关闭麦克风" : (store.invisible ? "转为可见并开麦" : "打开麦克风"),
                  systemImage: store.mic ? "mic.fill" : "mic.slash")
        }.buttonStyle(.borderedProminent).disabled(store.micPending)
        Button {
            store.togglePlayback()
        } label: {
            Label(store.muted ? "恢复收听" : "静音收听",
                  systemImage: store.muted ? "speaker.slash" : "speaker.wave.2")
        }.buttonStyle(.bordered)
    }
}
