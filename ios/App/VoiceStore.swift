import AVFAudio
import SwiftUI

@MainActor
final class VoiceStore: ObservableObject {
    enum Phase { case idle, connecting, listening, leaving }
    @Published var cookie = "" {
        didSet {
            guard cookie != oldValue else { return }
            rooms = []
            channels = []
            room = nil
            didLoadRooms = false
        }
    }
    @Published private(set) var didLoadRooms = false
    @Published private(set) var rooms = [VoiceRoom]()
    @Published private(set) var channels = [VoiceChannel]()
    @Published private(set) var room: VoiceRoom?
    @Published private(set) var channel: VoiceChannel?
    @Published private(set) var loading = false
    @Published private(set) var phase: Phase = .idle
    @Published var joinInvisible = true
    @Published private(set) var invisible = true
    @Published private(set) var mic = false
    @Published private(set) var micPending = false
    @Published private(set) var muted = false
    @Published var error: String?
    @Published var remoteURL = UserDefaults.standard.string(forKey: "remoteURL") ?? "" {
        didSet { UserDefaults.standard.set(remoteURL, forKey: "remoteURL") }
    }
    @Published var apiKey = TicketStore.read("remoteKey").flatMap { String(data: $0, encoding: .utf8) } ?? "" {
        didSet { TicketStore.save(Data(apiKey.utf8), id: "remoteKey") }
    }
    var tokenSource: String? { credentials?.source }
    let media = Media()
    private var credentials: Credentials?
    private var signalMonitor: Task<Void, Never>?
    @Published private(set) var requestedPublisher: String?
    private var waitingForSignal = false
    private var timeout: Task<Void, Never>?

    init() {
        media.micStopped = { [weak self] in self?.mic = false }
        media.changed = { [weak self] in
            self?.watchRequestedScreen()
            self?.objectWillChange.send()
        }
        media.warning = { [weak self] in self?.error = $0 }
        media.joined = { [weak self] in
            guard let self, self.phase == .connecting else { return }
            self.timeout?.cancel()
            self.phase = .listening
            self.watchRequestedScreen()
        }
        media.failed = { [weak self] message in
            guard let self, let session = self.credentials?.session_id else { return }
            self.error = message
            Task {
                guard self.credentials?.session_id == session else { return }
                await self.leave()
            }
        }
    }

    func discover() async {
        guard !loading, phase == .idle else { return }
        loading = true
        defer { loading = false }
        rooms = []
        room = nil
        channels = []
        didLoadRooms = false
        do {
            rooms = try await Signal.rooms(cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
            didLoadRooms = true
        }
        catch { self.error = error.localizedDescription }
    }

    func open(_ choice: VoiceRoom) async {
        guard !loading, phase == .idle else { return }
        loading = true
        defer { loading = false }
        room = choice
        channels = []
        do { channels = try await Signal.channels(in: choice.id, cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines)) }
        catch { self.error = error.localizedDescription }
    }

    private func watchRequestedScreen() {
        guard phase == .listening, let publisher = requestedPublisher,
              let stream = media.screens.first(where: { $0.value == publisher })?.key else { return }
        requestedPublisher = nil
        media.select(stream)
    }

    func selectScreen(_ stream: String?) {
        requestedPublisher = nil
        media.select(stream)
    }

    func join(_ target: VoiceChannel, watching publisher: String? = nil) async {
        guard let room, !loading, phase == .idle else { return }
        phase = .connecting
        requestedPublisher = publisher
        channel = target
        invisible = joinInvisible
        waitingForSignal = true
        do {
            let user = cookie.components(separatedBy: ";")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { $0.hasPrefix("user_heybox_id=") }
                .map { String($0.dropFirst("user_heybox_id=".count)) } ?? ""
            let candidate = invisible && !user.isEmpty
                ? await TicketResolver.cached(user: user, room: room.id, channel: target.id, address: remoteURL, key: apiKey)
                : nil
            guard phase == .connecting else { throw CancellationError() }
            let live = try await Signal.join(room: room.id, channel: target.id,
                                          cookie: cookie.trimmingCharacters(in: .whitespacesAndNewlines))
            let c = TicketResolver.select(candidate, live: live, room: room.id)
            waitingForSignal = false
            credentials = c
            guard phase == .connecting else {
                await finishLeaving()
                return
            }
            try media.connect(c, invisible: invisible)
            signalMonitor = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    let active = await Signal.active(c.session_id)
                    guard credentials?.session_id == c.session_id else { return }
                    if !active {
                        error = "频道信令已断开，请重新进入"
                        await leave()
                        return
                    }
                }
            }
            timeout = Task {
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard phase == .connecting else { return }
                error = "等待 RTC 入房确认超时"
                await leave()
            }
        } catch {
            waitingForSignal = false
            if phase == .connecting { self.error = error.localizedDescription }
            phase = .leaving
            await finishLeaving()
        }
    }

    func leave() async {
        guard phase != .idle, phase != .leaving else { return }
        phase = .leaving
        // join() releases a late signalling session before allowing another join.
        if waitingForSignal { return }
        await finishLeaving()
    }

    private func finishLeaving() async {
        signalMonitor?.cancel()
        signalMonitor = nil
        timeout?.cancel()
        timeout = nil
        requestedPublisher = nil
        media.disconnect()
        mic = false
        micPending = false
        muted = false
        let session = credentials?.session_id
        credentials = nil
        if let session { await Signal.leave(session) }
        channel = nil
        phase = .idle
    }

    func toggleMic() async {
        guard phase == .listening, !micPending, let session = credentials?.session_id else { return }
        micPending = true
        defer { if credentials?.session_id == session { micPending = false } }
        if !mic {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard phase == .listening, credentials?.session_id == session else { return }
            guard granted else { error = "请在系统设置中允许 VoiceDesk 使用麦克风"; return }
        }
        do {
            if !mic && invisible {
                try media.becomeVisible()
                invisible = false
            }
            try media.microphone(!mic)
            mic.toggle()
        } catch { self.error = error.localizedDescription }
    }

    func togglePlayback() {
        do {
            try media.setMuted(!muted)
            muted.toggle()
        } catch { self.error = error.localizedDescription }
    }

    func label(for stream: String) -> String {
        let user = media.screens[stream] ?? stream
        if let nickname = channel?.members?.first(where: { $0.user_id == user })?.nickname,
           !nickname.isEmpty { return nickname }
        return user
    }
}
