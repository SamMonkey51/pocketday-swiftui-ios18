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
    private let destination = AVPictureInPictureVideoCallViewController()
    private var controller: AVPictureInPictureController?
    private weak var surface: UIView?
    private weak var host: UIView?
    var failure: ((String) -> Void)?

    func prepare(_ view: UIView, host: UIView) {
        self.host = host
        surface = view
        if controller?.isPictureInPictureActive == true { return }
        attach(to: host)
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        destination.preferredContentSize = CGSize(width: 640, height: 360)
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: host, contentViewController: destination)
        controller = AVPictureInPictureController(contentSource: source)
        controller?.delegate = self
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
    }

    func ensureAttached(_ view: UIView, host: UIView) {
        self.host = host
        surface = view
        if controller?.isPictureInPictureActive == true { return }
        if view.superview !== host {
            prepare(view, host: host)
        } else {
            attach(to: host)
        }
    }

    private func attach(to parent: UIView) {
        guard let surface else { return }
        if surface.superview !== parent {
            surface.removeFromSuperview()
            parent.addSubview(surface)
        }
        surface.frame = parent.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
        else if controller.isPictureInPicturePossible { controller.startPictureInPicture() }
        else { failure?("画中画暂不可用，请检查系统设置并稍后重试") }
    }

    func stop() {
        controller?.stopPictureInPicture()
        controller?.delegate = nil
        controller = nil
        surface?.removeFromSuperview()
        surface = nil
        host = nil
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        attach(to: destination.view)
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

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && bounds.width > 1 && bounds.height > 1 {
            onSurfaceReady?()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let sizeChanged = size != lastSize
        if sizeChanged {
            lastSize = size
            zoomScale = 1
            canvas.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            contentOffset = .zero
        }
        for child in canvas.subviews where child.frame != canvas.bounds {
            child.frame = canvas.bounds
            child.setNeedsLayout()
            child.layoutIfNeeded()
        }
        if sizeChanged && window != nil {
            onSurfaceReady?()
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
        uiView.tapped = tapped
        uiView.onSurfaceReady = { [weak store] in
            store?.media.rebindVideoCanvas()
        }
        store.picture.ensureAttached(store.media.surface, host: uiView.canvas)
        uiView.setNeedsLayout()
    }
}
