import AVKit
import MediaPlayer
import SwiftUI

@MainActor
final class PlaybackControls {
    private var targets: [(MPRemoteCommand, Any)] = []

    func begin(title: String, change: @escaping @MainActor (Bool) -> Void) {
        end()
        let center = MPRemoteCommandCenter.shared()
        for (command, play) in [(center.playCommand, true), (center.pauseCommand, false)] {
            let token = command.addTarget { _ in
                Task { @MainActor in change(play) }
                return .success
            }
            targets.append((command, token))
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "VoiceDesk",
            MPNowPlayingInfoPropertyIsLiveStream: true
        ]
    }

    func update(muted: Bool) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = muted ? 0.0 : 1.0
    }

    func end() {
        for (command, token) in targets { command.removeTarget(token) }
        targets.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}

@MainActor
final class SharePicture: NSObject, AVPictureInPictureControllerDelegate {
    private var destination: AVPictureInPictureVideoCallViewController?
    private var controller: AVPictureInPictureController?
    private weak var surface: UIView?
    private weak var host: UIView?
    private weak var configuredHost: UIView?
    private var setupTask: Task<Void, Never>?
    private var setupTaskID: UInt64 = 0
    var failure: ((String) -> Void)?

    func prepare(_ view: UIView, host: UIView) {
        self.host = host
        surface = view
        if controller?.isPictureInPictureActive == true { return }
        attach(to: host)
        schedulePiPSetup(for: host)
    }

    func ensureAttached(_ view: UIView, host: UIView) {
        self.host = host
        surface = view
        if controller?.isPictureInPictureActive == true { return }
        if view.superview !== host {
            attach(to: host)
            schedulePiPSetup(for: host)
        } else {
            attach(to: host)
            if (configuredHost !== host || controller == nil) && setupTask == nil {
                schedulePiPSetup(for: host)
            }
        }
    }

    func releaseIfCurrent(host: UIView) {
        guard self.host === host else { return }
        setupTask?.cancel()
        setupTask = nil
        if controller?.isPictureInPictureActive != true {
            tearDownController()
            if surface?.superview === host {
                surface?.removeFromSuperview()
            }
        }
        self.host = nil
    }

    private func schedulePiPSetup(for targetHost: UIView) {
        setupTask?.cancel()
        setupTask = nil
        setupTaskID &+= 1
        let taskID = setupTaskID
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        setupTask = Task { @MainActor [weak self, weak targetHost] in
            defer {
                if let self, self.setupTaskID == taskID {
                    self.setupTask = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, let targetHost, self.setupTaskID == taskID, self.host === targetHost else { return }
            self.rebuildControllerIfReady(for: targetHost)
        }
    }

    private func rebuildControllerIfReady(for targetHost: UIView) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        guard controller?.isPictureInPictureActive != true else { return }
        guard targetHost.window != nil, targetHost.bounds.width > 1, targetHost.bounds.height > 1 else { return }
        if controller != nil && configuredHost === targetHost { return }

        tearDownController()

        let vc = AVPictureInPictureVideoCallViewController()
        vc.preferredContentSize = CGSize(width: 640, height: 360)
        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: targetHost,
            contentViewController: vc
        )
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        destination = vc
        controller = pip
        configuredHost = targetHost
    }

    private func tearDownController() {
        setupTask?.cancel()
        setupTask = nil
        if let existing = controller {
            existing.delegate = nil
            existing.contentSource = nil
        }
        controller = nil
        destination = nil
        configuredHost = nil
    }

    private func attach(to parent: UIView) {
        guard let surface else { return }
        var needsLayout = false
        if surface.superview !== parent {
            surface.removeFromSuperview()
            parent.addSubview(surface)
            needsLayout = true
        }
        if surface.frame != parent.bounds {
            surface.frame = parent.bounds
            needsLayout = true
        }
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if needsLayout {
            surface.setNeedsLayout()
        }
    }

    func toggle() {
        if controller == nil, let host {
            rebuildControllerIfReady(for: host)
        }
        guard let controller else {
            failure?("画中画暂不可用，请检查系统设置并稍后重试")
            return
        }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
        else if controller.isPictureInPicturePossible { controller.startPictureInPicture() }
        else { failure?("画中画暂不可用，请检查系统设置并稍后重试") }
    }

    func stop() {
        controller?.stopPictureInPicture()
        tearDownController()
        surface?.removeFromSuperview()
        surface = nil
        host = nil
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        if let destView = destination?.view {
            attach(to: destView)
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        if let host { attach(to: host) }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        if let host { attach(to: host) }
        failure?(error.localizedDescription)
    }
}

final class ShareScrollView: UIScrollView, UIScrollViewDelegate {
    let canvas = UIView()
    private var lastSize = CGSize.zero
    private var hasNotifiedMount = false
    private var readyTask: Task<Void, Never>?
    var tapped: (() -> Void)?
    var onSurfaceReady: (() -> Void)?

    init() {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .black
        canvas.backgroundColor = .black
        addSubview(canvas)
        let double = UITapGestureRecognizer(target: self, action: #selector(zoomAtPoint))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: self, action: #selector(toggleControls))
        single.require(toFail: double)
        addGestureRecognizer(single)
    }

    required init?(coder: NSCoder) { fatalError() }

    func cancelPendingReady() {
        readyTask?.cancel()
        readyTask = nil
    }

    private func scheduleSurfaceReady(immediate: Bool = false) {
        readyTask?.cancel()
        if immediate {
            readyTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.window != nil, self.bounds.width > 1, self.bounds.height > 1 else { return }
                self.hasNotifiedMount = true
                self.onSurfaceReady?()
            }
            return
        }
        readyTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, self.window != nil, self.bounds.width > 1, self.bounds.height > 1 else { return }
            self.hasNotifiedMount = true
            self.onSurfaceReady?()
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            hasNotifiedMount = false
            cancelPendingReady()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && bounds.width > 1 && bounds.height > 1 {
            scheduleSurfaceReady(immediate: !hasNotifiedMount)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let wasZero = lastSize == .zero
        let sizeChanged = size != lastSize
        if sizeChanged {
            lastSize = size
            if abs(zoomScale - 1) > 0.001 {
                zoomScale = 1
            }
            canvas.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            contentOffset = .zero
        }
        for child in canvas.subviews where child.frame != canvas.bounds {
            child.frame = canvas.bounds
            child.setNeedsLayout()
        }
        if sizeChanged && window != nil {
            scheduleSurfaceReady(immediate: wasZero || !hasNotifiedMount)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    @objc private func toggleControls() { tapped?() }

    @objc private func zoomAtPoint(_ tap: UITapGestureRecognizer) {
        if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
        let point = tap.location(in: canvas)
        let size = CGSize(width: bounds.width / 2, height: bounds.height / 2)
        zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                        width: size.width, height: size.height), animated: true)
    }
}

struct VideoSurface: UIViewRepresentable {
    let store: VoiceStore
    var tapped: (() -> Void)? = nil

    final class Coordinator {
        weak var store: VoiceStore?
        init(store: VoiceStore) { self.store = store }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeUIView(context: Context) -> ShareScrollView {
        let scroll = ShareScrollView()
        scroll.tapped = tapped
        scroll.onSurfaceReady = { [weak store] in
            store?.media.rebindVideoCanvas()
        }
        store.picture.prepare(store.media.surface, host: scroll.canvas)
        return scroll
    }

    func updateUIView(_ uiView: ShareScrollView, context: Context) {
        context.coordinator.store = store
        uiView.tapped = tapped
        uiView.onSurfaceReady = { [weak store] in
            store?.media.rebindVideoCanvas()
        }
        let needsAttach = store.media.surface.superview !== uiView.canvas || store.media.surface.frame != uiView.canvas.bounds
        store.picture.ensureAttached(store.media.surface, host: uiView.canvas)
        if needsAttach {
            uiView.setNeedsLayout()
        }
    }

    static func dismantleUIView(_ uiView: ShareScrollView, coordinator: Coordinator) {
        uiView.cancelPendingReady()
        uiView.onSurfaceReady = nil
        uiView.tapped = nil
        coordinator.store?.picture.releaseIfCurrent(host: uiView.canvas)
    }
}
