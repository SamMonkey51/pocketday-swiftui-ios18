import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import QuartzCore
import ReplayKit
import SwiftUI
import UIKit
import VideoToolbox

enum LocalShareMode: String, Equatable {
    case none
    case camera
    case screen
}

enum CameraOrientationMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case portrait = "portrait"
    case landscape = "landscape"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动旋转"
        case .portrait: return "锁定竖屏"
        case .landscape: return "锁定横屏"
        }
    }
    var shortLabel: String {
        switch self {
        case .auto: return "自动"
        case .portrait: return "竖屏"
        case .landscape: return "横屏"
        }
    }
    var icon: String {
        switch self {
        case .auto: return "iphone.gen3.radiowaves.left.and.right"
        case .portrait: return "iphone"
        case .landscape: return "iphone.landscape"
        }
    }
}

enum HeyboxShareQuality: String, CaseIterable, Identifiable {
    case p720f30 = "720p30"
    case p1080f30 = "1080p30"
    case p720f60 = "720p60"
    case p1080f60 = "1080p60"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .p720f30: return "720p 30帧"
        case .p1080f30: return "1080p 30帧"
        case .p720f60: return "720p 60帧"
        case .p1080f60: return "1080p 60帧"
        }
    }

    var shortEdge: Int {
        switch self {
        case .p720f30, .p720f60: return 720
        case .p1080f30, .p1080f60: return 1080
        }
    }

    var longEdge: Int {
        switch self {
        case .p720f30, .p720f60: return 1280
        case .p1080f30, .p1080f60: return 1920
        }
    }

    var fps: Int {
        switch self {
        case .p720f30, .p1080f30: return 30
        case .p720f60, .p1080f60: return 60
        }
    }

    var maxBitrateKbps: Int {
        switch self {
        case .p720f30: return 2200
        case .p1080f30: return 3800
        case .p720f60: return 3200
        case .p1080f60: return 5500
        }
    }

    func broadcastConfig(shareAudio: Bool) -> BroadcastShareConfig {
        BroadcastShareConfig(
            maxLongEdge: UInt16(longEdge),
            maxShortEdge: UInt16(shortEdge),
            fps: UInt8(fps),
            shareAudio: shareAudio
        )
    }
}

// MARK: - Camera Preview Host & SwiftUI Wrapper

@MainActor
final class CameraPreviewHostView: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()
    var onLayoutOrWindowChange: (@MainActor () -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        previewLayer.videoGravity = .resizeAspect
        layer.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onLayoutOrWindowChange?()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
        onLayoutOrWindowChange?()
    }
}

struct CameraPreviewSurface: UIViewRepresentable {
    let capturer: CameraShareCapturer
    var fill: Bool = false
    var tapped: (() -> Void)? = nil

    final class ContainerView: UIView {
        var tapped: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError() }

        @objc private func handleTap() {
            tapped?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            for sub in subviews where sub.frame != bounds {
                sub.frame = bounds
                sub.setNeedsLayout()
            }
        }
    }

    func makeUIView(context: Context) -> ContainerView {
        let view = ContainerView()
        view.tapped = tapped
        attachPreview(to: view)
        return view
    }

    func updateUIView(_ uiView: ContainerView, context: Context) {
        uiView.tapped = tapped
        capturer.previewHost.previewLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        attachPreview(to: uiView)
    }

    static func dismantleUIView(_ uiView: ContainerView, coordinator: ()) {
        uiView.tapped = nil
    }

    private func attachPreview(to container: ContainerView) {
        let host = capturer.previewHost
        if host.superview !== container {
            host.removeFromSuperview()
            container.addSubview(host)
        }
        host.frame = container.bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.setNeedsLayout()
    }
}

// MARK: - Camera Share Capturer (AVFoundation -> NV12 CVPixelBuffer -> VolcEngineRTC Screen Stream)

final class CameraShareCapturer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @MainActor let previewHost: CameraPreviewHostView

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.voicedesk.camera.session", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(label: "org.voicedesk.camera.output", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let stateLock = NSLock()

    // Owned exclusively by sessionQueue:
    private var activeInput: AVCaptureDeviceInput?
    private var activeDevice: AVCaptureDevice?
    private var sessionPosition: AVCaptureDevice.Position = .back
    private var currentQuality: HeyboxShareQuality = .p720f30
    private var mirrorFrontOutput = false
    private var torchEnabled = false
    private var notificationTokens: [NSObjectProtocol] = []

    // Synchronized under stateLock:
    private var running = false
    private var activeGeneration: UInt64 = 0
    private var switchGeneration: UInt64 = 0

    // Owned exclusively by MainActor:
    @MainActor private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @MainActor private var captureAngleObs: NSKeyValueObservation?
    @MainActor private var previewAngleObs: NSKeyValueObservation?
    @MainActor private var mainOrientationMode: CameraOrientationMode = .auto
    @MainActor private var mainPosition: AVCaptureDevice.Position = .back
    @MainActor private var mainSwitchGen: UInt64 = 0
    @MainActor private var lastLandscapeAngleByPosition: [AVCaptureDevice.Position: CGFloat] = [:]

    var onVideoFrame: ((CVPixelBuffer, CMTime, UInt64) -> Void)?
    var onInterrupted: ((String?, UInt64) -> Void)?
    var onError: ((String, UInt64) -> Void)?
    var onTorchAvailabilityChanged: ((Bool, Bool) -> Void)?

    @MainActor
    override init() {
        previewHost = CameraPreviewHostView()
        super.init()
        previewHost.previewLayer.session = session
        previewHost.onLayoutOrWindowChange = { [weak self] in
            self?.syncPreviewOrientation()
        }
    }

    deinit {
        stop()
    }

    func start(position: AVCaptureDevice.Position, quality: HeyboxShareQuality,
               orientationMode: CameraOrientationMode, mirrorFrontOutput: Bool,
               generation: UInt64,
               completion: @escaping (Result<Bool, Error>) -> Void) {
        DispatchQueue.main.async { [weak self] in
            self?.mainOrientationMode = orientationMode
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentQuality = quality
            self.mirrorFrontOutput = mirrorFrontOutput
            self.torchEnabled = false

            do {
                try self.configureSessionLocked(position: position, quality: quality, allowRollback: false)
                self.installNotificationsLocked()
                self.stateLock.lock()
                self.running = true
                self.activeGeneration = generation
                self.switchGeneration &+= 1
                let swGen = self.switchGeneration
                self.stateLock.unlock()
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                let deviceSnapshot = self.activeDevice
                let hasTorch = deviceSnapshot?.hasTorch == true && deviceSnapshot?.isTorchAvailable == true
                DispatchQueue.main.async {
                    self.lastLandscapeAngleByPosition.removeAll()
                    self.mainOrientationMode = orientationMode
                    if let dev = deviceSnapshot {
                        self.setupRotationCoordinatorOnMain(device: dev, position: position, switchGen: swGen)
                    }
                    self.onTorchAvailabilityChanged?(hasTorch, false)
                    completion(.success(hasTorch))
                }
            } catch {
                self.tearDownLocked()
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func stop() {
        // Immediately gate captureOutput & stale rotation callbacks before async teardown begins.
        stateLock.lock()
        running = false
        activeGeneration = 0
        switchGeneration &+= 1
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.tearDownRotationCoordinatorOnMain()
        }
        sessionQueue.async { [weak self] in
            self?.tearDownLocked()
        }
    }

    func switchCamera(to position: AVCaptureDevice.Position, completion: @escaping (Result<Bool, Error>) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let isRunningNow = self.running
            self.stateLock.unlock()
            guard isRunningNow else { return }

            do {
                try self.configureSessionLocked(position: position, quality: self.currentQuality, allowRollback: true)
                self.torchEnabled = false
                self.stateLock.lock()
                self.switchGeneration &+= 1
                let swGen = self.switchGeneration
                self.stateLock.unlock()
                let deviceSnapshot = self.activeDevice
                let hasTorch = deviceSnapshot?.hasTorch == true && deviceSnapshot?.isTorchAvailable == true
                DispatchQueue.main.async {
                    self.lastLandscapeAngleByPosition.removeValue(forKey: position)
                    if let dev = deviceSnapshot {
                        self.setupRotationCoordinatorOnMain(device: dev, position: position, switchGen: swGen)
                    }
                    self.onTorchAvailabilityChanged?(hasTorch, false)
                    completion(.success(hasTorch))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func updateQuality(_ quality: HeyboxShareQuality) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let isRunningNow = self.running
            self.stateLock.unlock()
            guard isRunningNow, self.currentQuality != quality else { return }
            self.currentQuality = quality
            if let device = self.activeDevice {
                self.session.beginConfiguration()
                self.applyFormatAndFPSLocked(device: device, quality: quality)
                self.session.commitConfiguration()
            }
        }
    }

    func setOrientationMode(_ mode: CameraOrientationMode) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mainOrientationMode = mode
            self.applyCaptureOrientationOnMain()
        }
    }

    func setMirrorFrontOutput(_ mirrored: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.mirrorFrontOutput = mirrored
            self.applyCaptureMirrorLocked()
        }
    }

    func setTorch(_ enabled: Bool, completion: @escaping (Bool) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.activeDevice, device.hasTorch, device.isTorchAvailable else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            var finalState = false
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if enabled {
                    try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                    finalState = true
                } else {
                    device.torchMode = .off
                    finalState = false
                }
            } catch {
                finalState = (device.torchMode == .on)
            }
            self.torchEnabled = finalState
            DispatchQueue.main.async { completion(finalState) }
        }
    }

    func resumeIfNeeded() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let isRunningNow = self.running
            self.stateLock.unlock()
            guard isRunningNow else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.syncPreviewOrientation()
                self.applyCaptureOrientationOnMain()
            }
        }
    }

    // MARK: - Internal Session Setup (sessionQueue only)

    private func turnOffTorchSafely(_ device: AVCaptureDevice?) {
        guard let device, device.hasTorch, device.torchMode != .off else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.torchMode = .off
        } catch {
            // Ignore lock failure during teardown/switch.
        }
    }

    private func configureSessionLocked(position: AVCaptureDevice.Position, quality: HeyboxShareQuality, allowRollback: Bool) throws {
        guard let device = bestCameraDevice(for: position) else {
            throw VoiceError(position == .front ? "未找到前置摄像头" : "未找到后置摄像头")
        }
        let newInput = try AVCaptureDeviceInput(device: device)

        let previousInput = activeInput
        let previousDevice = activeDevice
        let previousPosition = sessionPosition

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // Critical: never hijack AVAudioSession so VolcEngineRTC voice audio stays untouched.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.sessionPreset = .inputPriority

        if let oldInput = previousInput {
            turnOffTorchSafely(previousDevice)
            session.removeInput(oldInput)
        }

        guard session.canAddInput(newInput) else {
            if allowRollback, let oldInput = previousInput, session.canAddInput(oldInput) {
                session.addInput(oldInput)
                activeInput = oldInput
                activeDevice = previousDevice
                sessionPosition = previousPosition
            }
            throw VoiceError("无法连接摄像头输入设备")
        }
        session.addInput(newInput)
        activeInput = newInput
        activeDevice = device
        sessionPosition = position

        if !session.outputs.contains(videoOutput) {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
            guard session.canAddOutput(videoOutput) else {
                session.removeInput(newInput)
                if allowRollback, let oldInput = previousInput, session.canAddInput(oldInput) {
                    session.addInput(oldInput)
                    activeInput = oldInput
                    activeDevice = previousDevice
                    sessionPosition = previousPosition
                } else {
                    activeInput = nil
                    activeDevice = nil
                }
                throw VoiceError("无法配置摄像头视频输出")
            }
            session.addOutput(videoOutput)
        }

        applyFormatAndFPSLocked(device: device, quality: quality)
        applyCaptureMirrorLocked()
    }

    private func bestCameraDevice(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) {
            return wide
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInDualWideCamera, .builtInTripleCamera, .builtInUltraWideCamera],
            mediaType: .video,
            position: position
        )
        return discovery.devices.first
    }

    private func applyFormatAndFPSLocked(device: AVCaptureDevice, quality: HeyboxShareQuality) {
        let targetW = Int32(quality.longEdge)
        let targetH = Int32(quality.shortEdge)
        let targetFPS = Double(quality.fps)

        let nv12SubTypes: Set<FourCharCode> = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]

        var bestFormat: AVCaptureDevice.Format?
        var bestScore = Int.max

        for fmt in device.formats {
            let subType = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
            guard nv12SubTypes.contains(subType) else { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            guard dims.width >= targetW && dims.height >= targetH else { continue }
            let supportsFPS = fmt.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= targetFPS && $0.maxFrameRate >= targetFPS
            }
            let ratioPenalty = abs(Int(dims.width) * Int(targetH) - Int(dims.height) * Int(targetW))
            let sizePenalty = Int(dims.width - targetW) * 4 + Int(dims.height - targetH) * 4
            let fpsPenalty = supportsFPS ? 0 : 1_000_000
            let score = fpsPenalty + sizePenalty + (ratioPenalty / 1000)
            if score < bestScore {
                bestScore = score
                bestFormat = fmt
            }
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if let chosen = bestFormat {
                device.activeFormat = chosen
            }
            let ranges = device.activeFormat.videoSupportedFrameRateRanges
            if let range = ranges.first(where: { $0.maxFrameRate >= targetFPS }) ?? ranges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                let requested = CMTime(value: 1, timescale: CMTimeScale(max(1, quality.fps)))
                let dur = CMTimeMaximum(range.minFrameDuration, CMTimeMinimum(requested, range.maxFrameDuration))
                device.activeVideoMinFrameDuration = dur
                device.activeVideoMaxFrameDuration = dur
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
        } catch {
            // Keep default device format if lock fails.
        }
    }

    private func applyCaptureMirrorLocked() {
        guard let conn = videoOutput.connection(with: .video) else { return }
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = (sessionPosition == .front && mirrorFrontOutput)
        }
    }

    private func installNotificationsLocked() {
        removeNotificationsLocked()
        let center = NotificationCenter.default
        let t1 = center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            self.stateLock.lock()
            let gen = self.running ? self.activeGeneration : 0
            self.stateLock.unlock()
            guard gen != 0 else { return }
            let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber).flatMap {
                AVCaptureSession.InterruptionReason(rawValue: $0.intValue)
            }
            let text: String
            switch reason {
            case .videoDeviceNotAvailableInBackground:
                text = "应用已切到后台，相机共享暂时暂停"
            case .audioDeviceInUseByAnotherClient, .videoDeviceInUseByAnotherClient:
                text = "摄像头正被其他应用占用，已暂停"
            case .videoDeviceNotAvailableDueToSystemPressure:
                text = "设备温度偏高，系统暂时限制了摄像头"
            default:
                text = "相机采集暂时中断，恢复后将自动继续"
            }
            self.onInterrupted?(text, gen)
        }
        let t2 = center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            let gen = self.running ? self.activeGeneration : 0
            self.stateLock.unlock()
            guard gen != 0 else { return }
            self.onInterrupted?(nil, gen)
            self.resumeIfNeeded()
        }
        let t3 = center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            self.stateLock.lock()
            let gen = self.running ? self.activeGeneration : 0
            self.stateLock.unlock()
            guard gen != 0 else { return }
            if let err = note.userInfo?[AVCaptureSessionErrorKey] as? AVError, err.code == .mediaServicesWereReset {
                self.resumeIfNeeded()
            } else {
                self.onError?("摄像头采集发生异常，已停止相机共享", gen)
            }
        }
        notificationTokens = [t1, t2, t3]
    }

    private func removeNotificationsLocked() {
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    private func tearDownLocked() {
        stateLock.lock()
        running = false
        activeGeneration = 0
        switchGeneration &+= 1
        stateLock.unlock()

        removeNotificationsLocked()
        turnOffTorchSafely(activeDevice)
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        if let input = activeInput {
            session.removeInput(input)
            activeInput = nil
        }
        session.commitConfiguration()
        activeDevice = nil
        torchEnabled = false
    }

    // MARK: - Rotation Coordinator (MainActor only, versioned by switchGen)

    @MainActor
    private func tearDownRotationCoordinatorOnMain() {
        captureAngleObs?.invalidate()
        captureAngleObs = nil
        previewAngleObs?.invalidate()
        previewAngleObs = nil
        rotationCoordinator = nil
        mainSwitchGen = 0
    }

    @MainActor
    private func setupRotationCoordinatorOnMain(device: AVCaptureDevice, position: AVCaptureDevice.Position, switchGen: UInt64) {
        stateLock.lock()
        let isLatest = running && switchGeneration == switchGen
        stateLock.unlock()
        guard isLatest else { return }

        tearDownRotationCoordinatorOnMain()
        mainPosition = position
        mainSwitchGen = switchGen

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewHost.previewLayer)
        rotationCoordinator = coordinator

        previewAngleObs = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.mainSwitchGen == switchGen else { return }
                self.syncPreviewOrientation()
            }
        }
        captureAngleObs = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.mainSwitchGen == switchGen else { return }
                self.applyCaptureOrientationOnMain()
            }
        }
        syncPreviewOrientation()
        applyCaptureOrientationOnMain()
    }

    @MainActor
    private func syncPreviewOrientation() {
        guard let conn = previewHost.previewLayer.connection else { return }
        if let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview,
           conn.isVideoRotationAngleSupported(angle) {
            conn.videoRotationAngle = angle
        }
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = (mainPosition == .front)
        }
    }

    @MainActor
    private func defaultLandscapeAngle(for position: AVCaptureDevice.Position) -> CGFloat {
        let iface = previewHost.window?.windowScene?.interfaceOrientation
        if position == .front {
            return (iface == .landscapeLeft) ? 0 : 180
        } else {
            return (iface == .landscapeLeft) ? 180 : 0
        }
    }

    @MainActor
    private func applyCaptureOrientationOnMain() {
        let swGen = mainSwitchGen
        guard swGen != 0 else { return }
        let pos = mainPosition
        let horizonAngle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        if abs(horizonAngle - 0) < 1 || abs(horizonAngle - 180) < 1 {
            lastLandscapeAngleByPosition[pos] = horizonAngle
        }

        let chosenAngle: CGFloat
        switch mainOrientationMode {
        case .auto:
            chosenAngle = horizonAngle
        case .portrait:
            chosenAngle = 90
        case .landscape:
            if abs(horizonAngle - 0) < 1 || abs(horizonAngle - 180) < 1 {
                chosenAngle = horizonAngle
            } else {
                chosenAngle = lastLandscapeAngleByPosition[pos] ?? defaultLandscapeAngle(for: pos)
            }
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stillValid = self.running && self.switchGeneration == swGen
            self.stateLock.unlock()
            guard stillValid, let conn = self.videoOutput.connection(with: .video) else { return }
            if conn.isVideoRotationAngleSupported(chosenAngle) {
                conn.videoRotationAngle = chosenAngle
            }
            self.applyCaptureMirrorLocked()
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        stateLock.lock()
        let isRunningNow = running
        let gen = activeGeneration
        stateLock.unlock()
        guard isRunningNow, gen != 0, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onVideoFrame?(pb, pts, gen)
    }
}

// MARK: - Broadcast IPC Server (Kernel-Authenticated App Group UNIX Domain Socket)

final class BroadcastIPCServer {
    private final class DecisionBox {
        private let lock = NSLock()
        private var value: BroadcastAcceptDecision = .reject("无法获取录屏共享配置。")
        func set(_ newValue: BroadcastAcceptDecision) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
        func get() -> BroadcastAcceptDecision {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private let listenQueue = DispatchQueue(label: "org.voicedesk.broadcast.server.listen", qos: .utility)
    private let clientQueue = DispatchQueue(label: "org.voicedesk.broadcast.server.client", qos: .userInitiated)
    private let keepaliveQueue = DispatchQueue(label: "org.voicedesk.broadcast.server.keepalive", qos: .utility)
    private let audioQueue = DispatchQueue(label: "org.voicedesk.broadcast.server.audio", qos: .userInteractive)
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let audioLock = NSLock()
    private let videoSubmitLock = NSLock()

    private var listenFD: Int32 = -1
    private var listenGeneration: UInt64 = 0
    private var listenExpiresAt: Date = .distantPast
    private var clientFD: Int32 = -1
    private var clientGeneration: UInt64 = 0
    private var expectedSessionToken: Data?
    private var serverRunning = false

    // Owned exclusively by clientQueue (never invalidated from another thread!)
    private var rawPool: CVPixelBufferPool?
    private var rawPoolWidth = 0
    private var rawPoolHeight = 0
    private var rotatedPool: CVPixelBufferPool?
    private var rotatedPoolWidth = 0
    private var rotatedPoolHeight = 0
    private var rotationSession: VTPixelRotationSession?
    private var rotationSessionDegrees: UInt16 = 0

    // Protected exclusively by videoSubmitLock (serialized across clientQueue & keepaliveQueue)
    private var lastUprightFrame: CVPixelBuffer?
    private var lastFrameRotation: UInt16 = 0
    private var lastVideoFrameAt: CFTimeInterval = 0
    private var lastSubmittedTimestampNs: Int64 = 0
    private var broadcastPaused = false

    // Static-screen keepalive & 10ms audio pacer (timers mutated strictly under stateLock)
    private var timerGeneration: UInt64 = 0
    private var keepaliveTimer: DispatchSourceTimer?
    private var audioTimer: DispatchSourceTimer?
    private var audioRing = Data()
    private let audioChunkBytes = 480 * 2 * 2
    private let audioMaxBufferedBytes = 480 * 2 * 2 * 16 // 160ms cap

    var shouldAcceptConnection: (() -> BroadcastAcceptDecision)?
    var onBroadcastConnected: ((UInt64) -> Void)?
    var onBroadcastEnded: ((UInt64) -> Void)?
    var onBroadcastPaused: ((Bool, UInt64) -> Void)?
    var onVideoFrame: ((CVPixelBuffer, CMTime, UInt16, UInt64) -> Void)?
    var onAudioFrame: ((Data, UInt64) -> Void)?

    var isBroadcastConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return clientFD >= 0
    }

    func isCurrentClient(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return clientFD >= 0 && clientGeneration == generation
    }

    /// Starts a short-lived App Group UNIX domain socket listener with a per-session random token.
    /// Fails closed when App Group shared container is unavailable.
    func startListening(ttlSeconds: TimeInterval = 90) -> Result<Void, VoiceError> {
        guard let sockPath = BroadcastSharedAuth.socketPath() else {
            return .failure(VoiceError("系统录屏共享需要签名时保留 App Group 权限（group.<BundleID>）。请检查签名工具设置，或改用「相机共享」。"))
        }

        stateLock.lock()
        if serverRunning && listenFD >= 0 {
            let token = expectedSessionToken ?? BroadcastSharedAuth.generateToken()
            expectedSessionToken = token
            listenExpiresAt = Date().addingTimeInterval(ttlSeconds)
            let ok = BroadcastSharedAuth.writeTicket(token: token, ttlSeconds: ttlSeconds)
            stateLock.unlock()
            return ok ? .success(()) : .failure(VoiceError("无法写入录屏共享授权凭据，请稍后重试。"))
        }

        guard var unix = BroadcastSocketIO.makeUnixAddress(path: sockPath) else {
            stateLock.unlock()
            return .failure(VoiceError("录屏共享通道路径过长，无法初始化。"))
        }
        unlink(sockPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            stateLock.unlock()
            return .failure(VoiceError("无法创建录屏共享本地通道。"))
        }
        BroadcastSocketIO.configureUnix(fd, bufferBytes: 1024 * 1024)

        let bindRC = withUnsafePointer(to: &unix.addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, unix.length)
            }
        }
        guard bindRC == 0, Darwin.listen(fd, 2) == 0 else {
            Darwin.close(fd)
            unlink(sockPath)
            stateLock.unlock()
            return .failure(VoiceError("无法监听录屏共享本地通道，请稍后重试。"))
        }

        let token = BroadcastSharedAuth.generateToken()
        guard BroadcastSharedAuth.writeTicket(token: token, ttlSeconds: ttlSeconds) else {
            Darwin.close(fd)
            unlink(sockPath)
            stateLock.unlock()
            return .failure(VoiceError("无法写入录屏共享授权凭据，请检查 App Group 权限。"))
        }

        listenFD = fd
        listenGeneration &+= 1
        let gen = listenGeneration
        listenExpiresAt = Date().addingTimeInterval(ttlSeconds)
        expectedSessionToken = token
        serverRunning = true
        stateLock.unlock()

        startAcceptLoop(fd: fd, generation: gen, socketPath: sockPath)
        return .success(())
    }

    /// Stops accepting new connections without tearing down an already connected active broadcast.
    func stopListening() {
        stateLock.lock()
        serverRunning = false
        listenGeneration &+= 1
        listenExpiresAt = .distantPast
        expectedSessionToken = nil
        BroadcastSharedAuth.clearTicketAndSocket()
        stateLock.unlock()
    }

    func updateConfig(_ config: BroadcastShareConfig) {
        writeLock.lock()
        stateLock.lock()
        let fd = clientFD
        stateLock.unlock()
        if fd >= 0 {
            _ = BroadcastSocketIO.sendPacket(fd: fd, type: .config, payload: config.encode())
        }
        writeLock.unlock()
        if !config.shareAudio {
            audioLock.lock()
            audioRing.removeAll(keepingCapacity: true)
            audioLock.unlock()
        }
    }

    func stopActiveBroadcast(reason: String = "VoiceDesk 已停止屏幕共享。") {
        // Hold writeLock across send AND shutdown so readLoop defer cannot close/reuse fd before shutdown runs.
        writeLock.lock()
        stateLock.lock()
        let fd = clientFD
        let prevGen = clientGeneration
        clientFD = -1
        clientGeneration &+= 1
        stateLock.unlock()

        if fd >= 0 {
            _ = BroadcastSocketIO.sendPacket(fd: fd, type: .stop, payload: Data(reason.utf8))
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        writeLock.unlock()

        videoSubmitLock.lock()
        lastUprightFrame = nil
        lastFrameRotation = 0
        videoSubmitLock.unlock()

        stopTimers(forGeneration: prevGen)
    }

    func stopServer() {
        stopListening()
        stopActiveBroadcast()
        clientQueue.async { [weak self] in
            self?.releaseVideoResourcesOnClientQueue()
        }
    }

    private func startAcceptLoop(fd: Int32, generation: UInt64, socketPath: String) {
        listenQueue.async { [weak self] in
            defer {
                // Sole owner responsible for closing this listening descriptor.
                // Clear shared files strictly under stateLock and only when this generation is still current.
                Darwin.close(fd)
                self?.stateLock.lock()
                if let self, self.listenFD == fd {
                    self.listenFD = -1
                    if self.listenGeneration == generation {
                        self.serverRunning = false
                        self.expectedSessionToken = nil
                        BroadcastSharedAuth.clearTicketAndSocket()
                    }
                }
                self?.stateLock.unlock()
            }

            while let self {
                self.stateLock.lock()
                let expired = Date() >= self.listenExpiresAt
                let keepGoing = self.serverRunning && self.listenGeneration == generation && !expired
                self.stateLock.unlock()
                if !keepGoing { return }

                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let prc = Darwin.poll(&pfd, 1, 200)
                if prc < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if prc == 0 {
                    continue
                }
                if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    return
                }

                var clientAddr = sockaddr_un()
                var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(fd, sockPtr, &addrLen)
                    }
                }
                if cfd < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return
                }
                self.handleIncomingClient(cfd, expectedListenGen: generation)
            }
        }
    }

    private func handleIncomingClient(_ cfd: Int32, expectedListenGen: UInt64) {
        BroadcastSocketIO.configureUnix(cfd, bufferBytes: 1024 * 1024)
        BroadcastSocketIO.setTimeout(cfd, milliseconds: 3000, option: SO_RCVTIMEO)

        guard let hello = BroadcastSocketIO.readPacket(fd: cfd),
              hello.type == .hello,
              hello.payload.count == 1 + BroadcastIPC.tokenLength,
              hello.payload[0] == BroadcastIPC.version else {
            Darwin.close(cfd)
            return
        }
        let clientToken = hello.payload.subdata(in: 1..<(1 + BroadcastIPC.tokenLength))

        stateLock.lock()
        let alreadyActive = clientFD >= 0 || !serverRunning || listenGeneration != expectedListenGen || Date() >= listenExpiresAt
        let expectedToken = expectedSessionToken
        stateLock.unlock()

        if alreadyActive {
            _ = BroadcastSocketIO.sendPacket(fd: cfd, type: .reject, payload: Data("当前已有正在进行的录屏共享或授权已超时。".utf8))
            Darwin.close(cfd)
            return
        }
        guard let expectedToken, clientToken == expectedToken else {
            _ = BroadcastSocketIO.sendPacket(fd: cfd, type: .reject, payload: Data("录屏授权令牌无效或已过期，请重新点击「录屏共享」。".utf8))
            Darwin.close(cfd)
            return
        }

        let decision: BroadcastAcceptDecision = {
            guard let handler = shouldAcceptConnection else {
                return .reject("VoiceDesk 当前未在黑盒语音频道中。")
            }
            let box = DecisionBox()
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                box.set(handler())
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 2.0)
            return box.get()
        }()

        switch decision {
        case .reject(let msg):
            _ = BroadcastSocketIO.sendPacket(fd: cfd, type: .reject, payload: Data(msg.utf8))
            Darwin.close(cfd)
            return
        case .accept(let initialConfig):
            BroadcastSocketIO.setTimeout(cfd, milliseconds: 0, option: SO_RCVTIMEO)
            BroadcastSocketIO.setTimeout(cfd, milliseconds: 1000, option: SO_SNDTIMEO)

            // Atomically re-validate listener generation & single-use token and claim the client slot before sending .config.
            stateLock.lock()
            let stillValid = serverRunning &&
                listenGeneration == expectedListenGen &&
                clientFD < 0 &&
                Date() < listenExpiresAt &&
                expectedSessionToken == clientToken
            guard stillValid else {
                stateLock.unlock()
                _ = BroadcastSocketIO.sendPacket(fd: cfd, type: .reject, payload: Data("录屏共享授权已失效，请重新点击「录屏共享」。".utf8))
                Darwin.close(cfd)
                return
            }
            // Consume single-use ticket & stop listening immediately while holding stateLock.
            serverRunning = false
            listenGeneration &+= 1
            listenExpiresAt = .distantPast
            expectedSessionToken = nil
            BroadcastSharedAuth.clearTicketAndSocket()

            clientFD = cfd
            clientGeneration &+= 1
            let connGen = clientGeneration
            stateLock.unlock()

            videoSubmitLock.lock()
            lastUprightFrame = nil
            lastFrameRotation = 0
            lastVideoFrameAt = 0
            lastSubmittedTimestampNs = 0
            broadcastPaused = false
            videoSubmitLock.unlock()

            writeLock.lock()
            let sent = BroadcastSocketIO.sendPacket(
                fd: cfd,
                type: .config,
                payload: initialConfig.encode(echoToken: clientToken)
            )
            if !sent {
                stateLock.lock()
                if clientFD == cfd && clientGeneration == connGen {
                    clientFD = -1
                    clientGeneration &+= 1
                }
                stateLock.unlock()
                Darwin.shutdown(cfd, SHUT_RDWR)
                Darwin.close(cfd)
            }
            writeLock.unlock()
            guard sent else { return }

            startTimers(forGeneration: connGen)
            DispatchQueue.main.async { [weak self] in
                self?.onBroadcastConnected?(connGen)
            }

            clientQueue.async { [weak self] in
                self?.readLoop(fd: cfd, generation: connGen)
            }
        }
    }

    private func readLoop(fd: Int32, generation: UInt64) {
        defer {
            var shouldNotifyEnded = false
            // Acquire writeLock before close so no concurrent shutdown/send can race with descriptor reuse.
            writeLock.lock()
            stateLock.lock()
            if clientFD == fd && clientGeneration == generation {
                clientFD = -1
                clientGeneration &+= 1
                shouldNotifyEnded = true
            }
            stateLock.unlock()
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            writeLock.unlock()

            videoSubmitLock.lock()
            lastUprightFrame = nil
            lastFrameRotation = 0
            lastSubmittedTimestampNs = 0
            broadcastPaused = false
            videoSubmitLock.unlock()

            releaseVideoResourcesOnClientQueue()
            stopTimers(forGeneration: generation)

            if shouldNotifyEnded {
                DispatchQueue.main.async { [weak self] in
                    self?.onBroadcastEnded?(generation)
                }
            }
        }

        while true {
            guard let packet = BroadcastSocketIO.readPacket(fd: fd) else { return }
            stateLock.lock()
            let stillCurrent = (clientFD == fd && clientGeneration == generation)
            stateLock.unlock()
            guard stillCurrent else { return }

            switch packet.type {
            case .videoFrame:
                videoSubmitLock.lock()
                let wasPaused = broadcastPaused
                if wasPaused { broadcastPaused = false }
                videoSubmitLock.unlock()
                if wasPaused {
                    DispatchQueue.main.async { [weak self] in
                        self?.onBroadcastPaused?(false, generation)
                    }
                }
                autoreleasepool {
                    processIncomingVideo(packet.payload, generation: generation)
                }
            case .audioApp:
                videoSubmitLock.lock()
                let pausedNow = broadcastPaused
                videoSubmitLock.unlock()
                if !pausedNow {
                    processIncomingAudio(packet.payload)
                }
            case .pause:
                videoSubmitLock.lock()
                broadcastPaused = true
                lastUprightFrame = nil
                lastFrameRotation = 0
                videoSubmitLock.unlock()
                audioLock.lock()
                audioRing.removeAll(keepingCapacity: true)
                audioLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    self?.onBroadcastPaused?(true, generation)
                }
            case .resume:
                videoSubmitLock.lock()
                broadcastPaused = false
                videoSubmitLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    self?.onBroadcastPaused?(false, generation)
                }
            default:
                break
            }
        }
    }

    private func releaseVideoResourcesOnClientQueue() {
        if let rot = rotationSession {
            VTPixelRotationSessionInvalidate(rot)
            rotationSession = nil
        }
        rotationSessionDegrees = 0
        rawPool = nil
        rawPoolWidth = 0
        rawPoolHeight = 0
        rotatedPool = nil
        rotatedPoolWidth = 0
        rotatedPoolHeight = 0
    }

    private func processIncomingVideo(_ payload: Data, generation: UInt64) {
        guard payload.count >= BroadcastIPC.videoMetaSize else { return }
        let width = Int((UInt16(payload[0]) << 8) | UInt16(payload[1]))
        let height = Int((UInt16(payload[2]) << 8) | UInt16(payload[3]))
        let rotationDegrees = (UInt16(payload[4]) << 8) | UInt16(payload[5])
        let tsNs = payload.withUnsafeBytes { raw -> Int64 in
            var v: Int64 = 0
            withUnsafeMutableBytes(of: &v) { $0.copyMemory(from: UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: 6), count: 8)) }
            return Int64(bigEndian: v)
        }
        let yLen = Int((UInt32(payload[14]) << 24) | (UInt32(payload[15]) << 16) | (UInt32(payload[16]) << 8) | UInt32(payload[17]))
        let uvLen = Int((UInt32(payload[18]) << 24) | (UInt32(payload[19]) << 16) | (UInt32(payload[20]) << 8) | UInt32(payload[21]))
        let longEdge = max(width, height)
        let shortEdge = min(width, height)
        guard width >= 2, height >= 2, width % 2 == 0, height % 2 == 0,
              longEdge <= BroadcastIPC.maxLongEdgeBound, shortEdge <= BroadcastIPC.maxShortEdgeBound,
              yLen == width * height, uvLen == width * (height / 2),
              payload.count >= BroadcastIPC.videoMetaSize + yLen + uvLen else {
            return
        }

        guard let rawPB = dequeuePixelBuffer(pool: &rawPool, cachedW: &rawPoolWidth, cachedH: &rawPoolHeight, width: width, height: height) else {
            return
        }
        guard CVPixelBufferLockBaseAddress(rawPB, []) == kCVReturnSuccess else { return }
        if let yDst = CVPixelBufferGetBaseAddressOfPlane(rawPB, 0),
           let uvDst = CVPixelBufferGetBaseAddressOfPlane(rawPB, 1) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(rawPB, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(rawPB, 1)
            let uvHeight = height / 2
            payload.withUnsafeBytes { raw in
                let ySrc = raw.baseAddress!.advanced(by: BroadcastIPC.videoMetaSize)
                if yStride == width {
                    yDst.copyMemory(from: ySrc, byteCount: yLen)
                } else {
                    for row in 0..<height {
                        yDst.advanced(by: row * yStride).copyMemory(from: ySrc.advanced(by: row * width), byteCount: width)
                    }
                }
                let uvSrc = ySrc.advanced(by: yLen)
                if uvStride == width {
                    uvDst.copyMemory(from: uvSrc, byteCount: uvLen)
                } else {
                    for row in 0..<uvHeight {
                        uvDst.advanced(by: row * uvStride).copyMemory(from: uvSrc.advanced(by: row * width), byteCount: width)
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(rawPB, [])

        let finalPB: CVPixelBuffer
        let remainingRotation: UInt16
        if rotationDegrees == 90 || rotationDegrees == 180 || rotationDegrees == 270 {
            if let rotated = rotatePixelBufferToUpright(rawPB, width: width, height: height, degrees: rotationDegrees) {
                finalPB = rotated
                remainingRotation = 0
            } else {
                finalPB = rawPB
                remainingRotation = rotationDegrees
            }
        } else {
            finalPB = rawPB
            remainingRotation = 0
        }

        videoSubmitLock.lock()
        stateLock.lock()
        let active = (clientGeneration == generation && clientFD >= 0)
        stateLock.unlock()
        guard active, !broadcastPaused else {
            videoSubmitLock.unlock()
            return
        }
        let nowSec = CACurrentMediaTime()
        lastUprightFrame = finalPB
        lastFrameRotation = remainingRotation
        lastVideoFrameAt = nowSec
        let rawNs: Int64 = tsNs > 0 ? tsNs : Int64(nowSec * 1_000_000_000)
        let monotonicNs = max(rawNs, lastSubmittedTimestampNs + 1_000_000)
        lastSubmittedTimestampNs = monotonicNs
        let cmTime = CMTime(value: monotonicNs, timescale: 1_000_000_000)
        onVideoFrame?(finalPB, cmTime, remainingRotation, generation)
        videoSubmitLock.unlock()
    }

    private func rotatePixelBufferToUpright(_ src: CVPixelBuffer, width: Int, height: Int, degrees: UInt16) -> CVPixelBuffer? {
        let vtRotation: CFString
        let dstW: Int
        let dstH: Int
        switch degrees {
        case 90:
            vtRotation = kVTRotation_CW90
            dstW = height
            dstH = width
        case 180:
            vtRotation = kVTRotation_180
            dstW = width
            dstH = height
        case 270:
            vtRotation = kVTRotation_CCW90
            dstW = height
            dstH = width
        default:
            return src
        }

        if rotationSession == nil || rotationSessionDegrees != degrees {
            if let old = rotationSession {
                VTPixelRotationSessionInvalidate(old)
                rotationSession = nil
            }
            var created: VTPixelRotationSession?
            guard VTPixelRotationSessionCreate(kCFAllocatorDefault, &created) == noErr,
                  let session = created else { return nil }
            guard VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_Rotation, value: vtRotation) == noErr else {
                VTPixelRotationSessionInvalidate(session)
                return nil
            }
            rotationSession = session
            rotationSessionDegrees = degrees
        }
        guard let session = rotationSession,
              let dst = dequeuePixelBuffer(pool: &rotatedPool, cachedW: &rotatedPoolWidth, cachedH: &rotatedPoolHeight, width: dstW, height: dstH) else {
            return nil
        }
        guard VTPixelRotationSessionRotateImage(session, src, dst) == noErr else { return nil }
        return dst
    }

    private func dequeuePixelBuffer(pool: inout CVPixelBufferPool?, cachedW: inout Int, cachedH: inout Int,
                                    width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || cachedW != width || cachedH != height {
            var createdPool: CVPixelBufferPool?
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 3
            ]
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &createdPool) == kCVReturnSuccess,
                  let newPool = createdPool else {
                return nil
            }
            pool = newPool
            cachedW = width
            cachedH = height
        }
        guard let activePool = pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, activePool, &out) == kCVReturnSuccess else {
            return nil
        }
        return out
    }

    private func processIncomingAudio(_ payload: Data) {
        guard payload.count > 6 else { return }
        let pcm = payload.subdata(in: 6..<payload.count)
        guard !pcm.isEmpty else { return }
        audioLock.lock()
        audioRing.append(pcm)
        if audioRing.count > audioMaxBufferedBytes {
            audioRing.removeFirst(audioRing.count - audioMaxBufferedBytes)
        }
        audioLock.unlock()
    }

    private func startTimers(forGeneration generation: UInt64) {
        // Run keepalive timer on keepaliveQueue (so it still fires while readLoop blocks in recv())
        // and serialize frame submission & monotonic timestamps with processIncomingVideo via videoSubmitLock.
        let ka = DispatchSource.makeTimerSource(queue: keepaliveQueue)
        ka.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        ka.setEventHandler { [weak self] in
            guard let self else { return }
            self.videoSubmitLock.lock()
            defer { self.videoSubmitLock.unlock() }
            self.stateLock.lock()
            let active = (self.clientFD >= 0 && self.clientGeneration == generation)
            self.stateLock.unlock()
            guard active, !self.broadcastPaused, let pb = self.lastUprightFrame else { return }
            let nowSec = CACurrentMediaTime()
            guard (nowSec - self.lastVideoFrameAt) >= 0.22 else { return }
            let rawNs = Int64(nowSec * 1_000_000_000)
            let monotonicNs = max(rawNs, self.lastSubmittedTimestampNs + 1_000_000)
            self.lastSubmittedTimestampNs = monotonicNs
            let ts = CMTime(value: monotonicNs, timescale: 1_000_000_000)
            self.onVideoFrame?(pb, ts, self.lastFrameRotation, generation)
        }

        let at = DispatchSource.makeTimerSource(queue: audioQueue)
        at.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
        at.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let active = (self.clientFD >= 0 && self.clientGeneration == generation)
            self.stateLock.unlock()
            guard active else { return }

            self.audioLock.lock()
            guard self.audioRing.count >= self.audioChunkBytes else {
                self.audioLock.unlock()
                return
            }
            let chunk = self.audioRing.prefix(self.audioChunkBytes)
            self.audioRing.removeFirst(self.audioChunkBytes)
            self.audioLock.unlock()
            self.onAudioFrame?(Data(chunk), generation)
        }

        stateLock.lock()
        let oldKA = keepaliveTimer
        let oldAT = audioTimer
        keepaliveTimer = ka
        audioTimer = at
        timerGeneration = generation
        stateLock.unlock()

        oldKA?.cancel()
        oldAT?.cancel()
        ka.resume()
        at.resume()
    }

    private func stopTimers(forGeneration generation: UInt64) {
        stateLock.lock()
        guard timerGeneration == generation else {
            stateLock.unlock()
            return
        }
        let oldKA = keepaliveTimer
        let oldAT = audioTimer
        keepaliveTimer = nil
        audioTimer = nil
        timerGeneration = 0
        stateLock.unlock()

        oldKA?.cancel()
        oldAT?.cancel()

        audioLock.lock()
        audioRing.removeAll(keepingCapacity: false)
        audioLock.unlock()
    }
}

// MARK: - System ReplayKit Broadcast Picker (Works with Re-Signed IPAs)

enum BroadcastExtensionLocator {
    static func discoverExtensionBundleID() -> String? {
        if let pluginsURL = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(at: pluginsURL, includingPropertiesForKeys: nil) {
            for url in items where url.pathExtension == "appex" {
                if let bundle = Bundle(url: url),
                   let ext = bundle.infoDictionary?["NSExtension"] as? [String: Any],
                   (ext["NSExtensionPointIdentifier"] as? String) == "com.apple.broadcast-services-upload",
                   let bid = bundle.bundleIdentifier {
                    return bid
                }
            }
        }
        return Bundle.main.bundleIdentifier.map { $0 + ".BroadcastUpload" }
    }
}

struct SystemBroadcastPickerTrigger: UIViewRepresentable {
    var onBeforeTap: (() -> Void)? = nil

    final class WrapperView: UIView {
        let picker = RPSystemBroadcastPickerView(frame: .zero)
        var onBeforeTap: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            picker.showsMicrophoneButton = false
            picker.preferredExtension = BroadcastExtensionLocator.discoverExtensionBundleID()
            picker.backgroundColor = .clear
            for sub in picker.subviews {
                if let btn = sub as? UIButton {
                    btn.setImage(nil, for: .normal)
                    btn.setTitle(nil, for: .normal)
                    btn.backgroundColor = .clear
                    btn.addTarget(self, action: #selector(handleTouchDown), for: .touchDown)
                }
            }
            addSubview(picker)
        }

        required init?(coder: NSCoder) { fatalError() }

        @objc private func handleTouchDown() {
            onBeforeTap?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            picker.frame = bounds
            for sub in picker.subviews {
                sub.frame = picker.bounds
            }
        }
    }

    func makeUIView(context: Context) -> WrapperView {
        let v = WrapperView()
        v.onBeforeTap = onBeforeTap
        return v
    }

    func updateUIView(_ uiView: WrapperView, context: Context) {
        uiView.onBeforeTap = onBeforeTap
        uiView.picker.preferredExtension = BroadcastExtensionLocator.discoverExtensionBundleID()
    }
}
