import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import ImageIO
import QuartzCore
import ReplayKit
import VideoToolbox

final class SampleHandler: RPBroadcastSampleHandler {
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let videoLock = NSLock()
    private let audioLock = NSLock()
    private let controlQueue = DispatchQueue(label: "org.voicedesk.broadcast.control", qos: .utility)

    private var socketFD: Int32 = -1
    private var config = BroadcastShareConfig.defaultConfig
    private var finished = false

    // Video throttle + single-slot reuse (strictly bounded under 50 MB Jetsam limit)
    private var isProcessingVideo = false
    private var lastVideoSentTime: CFTimeInterval = 0
    private var transferSession: VTPixelTransferSession?
    private var scaledBuffer: CVPixelBuffer?
    private var scaledWidth = 0
    private var scaledHeight = 0
    private var packedVideoPayload = Data()

    // Audio converter cache -> 48 kHz Stereo Little-Endian Int16 Interleaved
    private var audioConverter: AVAudioConverter?
    private var audioInputSampleRate: Double = 0
    private var audioInputChannels: UInt32 = 0
    private var audioSrcFormat: AVAudioFormat?
    private let targetAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 48000,
        channels: 2,
        interleaved: true
    )!

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // Fail closed: require kernel-enforced App Group shared container + short-lived per-session token.
        guard let sockPath = BroadcastSharedAuth.socketPath() else {
            finishWithMessage("未检测到 App Group 共享容器权限，签名安装时请保留 App Group（group.<BundleID>）；若无法配置，可改用「相机共享」。")
            return
        }
        guard let ticket = BroadcastSharedAuth.readTicket(),
              let sessionToken = BroadcastSharedAuth.dataFromHex(ticket.tokenHex) else {
            finishWithMessage("未检测到有效的 VoiceDesk 录屏授权，请在 VoiceDesk 黑盒频道内点击「录屏共享」后再开始。")
            return
        }

        guard let fd = connectToHostSocket(path: sockPath) else {
            finishWithMessage("未检测到正在等待录屏的 VoiceDesk 黑盒频道，请先在 VoiceDesk 黑盒频道中点击「录屏共享」。")
            return
        }

        // Send HELLO packet: [version: 1B][sessionToken: 16B]
        var hello = Data(capacity: 1 + sessionToken.count)
        hello.append(BroadcastIPC.version)
        hello.append(sessionToken)
        guard BroadcastSocketIO.sendPacket(fd: fd, type: .hello, payload: hello) else {
            Darwin.close(fd)
            finishWithMessage("无法向 VoiceDesk 发送录屏握手信号，请重试。")
            return
        }

        // Wait up to 3 seconds for CONFIG or REJECT from main app
        BroadcastSocketIO.setTimeout(fd, milliseconds: 3000, option: SO_RCVTIMEO)
        guard let reply = BroadcastSocketIO.readPacket(fd: fd) else {
            Darwin.close(fd)
            finishWithMessage("VoiceDesk 未响应录屏连接，请确认已在黑盒语音频道中开启录屏共享。")
            return
        }

        if reply.type == .reject {
            Darwin.close(fd)
            let reason = String(data: reply.payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            finishWithMessage((reason?.isEmpty == false) ? reason! : "VoiceDesk 拒绝了本次录屏共享。")
            return
        }

        guard reply.type == .config,
              let decoded = BroadcastShareConfig.decode(reply.payload),
              decoded.echoToken == sessionToken else {
            Darwin.close(fd)
            finishWithMessage("VoiceDesk 录屏握手校验失败，已中止以保护隐私。")
            return
        }

        // Clear receive timeout for long-lived control loop; keep bounded send timeout (500ms) so backpressure never stalls ReplayKit.
        BroadcastSocketIO.setTimeout(fd, milliseconds: 0, option: SO_RCVTIMEO)
        BroadcastSocketIO.setTimeout(fd, milliseconds: 500, option: SO_SNDTIMEO)

        stateLock.lock()
        socketFD = fd
        config = decoded.config
        finished = false
        stateLock.unlock()

        startControlReader(fd: fd)
    }

    override func broadcastPaused() {
        audioLock.lock()
        audioRing.removeAll(keepingCapacity: false)
        audioLock.unlock()

        writeLock.lock()
        stateLock.lock()
        let fd = (!finished && socketFD >= 0) ? socketFD : -1
        stateLock.unlock()
        if fd >= 0 {
            _ = BroadcastSocketIO.sendPacket(fd: fd, type: .pause, payload: Data())
        }
        writeLock.unlock()
    }

    override func broadcastResumed() {
        writeLock.lock()
        stateLock.lock()
        let fd = (!finished && socketFD >= 0) ? socketFD : -1
        stateLock.unlock()
        if fd >= 0 {
            _ = BroadcastSocketIO.sendPacket(fd: fd, type: .resume, payload: Data())
        }
        writeLock.unlock()
    }

    override func broadcastFinished() {
        tearDown(notifyFinished: false, message: nil)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        autoreleasepool {
            switch sampleBufferType {
            case .video:
                handleVideoSample(sampleBuffer)
            case .audioApp:
                handleAppAudioSample(sampleBuffer)
            case .audioMic:
                // Mic is captured directly by VoiceDesk main app via VolcEngineRTC.
                break
            @unknown default:
                break
            }
        }
    }

    // MARK: - Connection & Control Loop

    private func connectToHostSocket(path: String) -> Int32? {
        guard var unix = BroadcastSocketIO.makeUnixAddress(path: path) else { return nil }
        for attempt in 0..<3 {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            // Keep socket buffers modest (512 KB) to stay comfortably under the 50 MB Jetsam limit.
            BroadcastSocketIO.configureUnix(fd, bufferBytes: 512 * 1024)
            BroadcastSocketIO.setTimeout(fd, milliseconds: 600, option: SO_SNDTIMEO)
            let rc = withUnsafePointer(to: &unix.addr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, unix.length)
                }
            }
            if rc == 0 {
                return fd
            }
            Darwin.close(fd)
            if attempt < 2 {
                usleep(200_000)
            }
        }
        return nil
    }

    private func startControlReader(fd: Int32) {
        controlQueue.async { [weak self] in
            defer {
                // Sole owner responsible for closing the connected client descriptor.
                self?.writeLock.lock()
                self?.stateLock.lock()
                if self?.socketFD == fd {
                    self?.socketFD = -1
                }
                self?.stateLock.unlock()
                Darwin.shutdown(fd, SHUT_RDWR)
                self?.writeLock.unlock()
                Darwin.close(fd)
            }
            while let self {
                guard let packet = BroadcastSocketIO.readPacket(fd: fd) else {
                    self.tearDown(notifyFinished: true, message: "VoiceDesk 已结束本次屏幕共享。")
                    return
                }
                switch packet.type {
                case .config:
                    if let decoded = BroadcastShareConfig.decode(packet.payload) {
                        self.stateLock.lock()
                        self.config = decoded.config
                        self.stateLock.unlock()
                    }
                case .stop, .reject:
                    let msg = String(data: packet.payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.tearDown(
                        notifyFinished: true,
                        message: (msg?.isEmpty == false) ? msg! : "VoiceDesk 已停止屏幕共享。"
                    )
                    return
                default:
                    break
                }
            }
        }
    }

    private func finishWithMessage(_ message: String) {
        let err = NSError(
            domain: "org.voicedesk.broadcast",
            code: 0,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
        finishBroadcastWithError(err)
    }

    private func tearDown(notifyFinished: Bool, message: String?) {
        writeLock.lock()
        stateLock.lock()
        let alreadyFinished = finished
        finished = true
        let fd = socketFD
        socketFD = -1
        stateLock.unlock()
        // Shutdown while holding writeLock so controlQueue defer cannot close/reuse fd concurrently.
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        writeLock.unlock()

        // Safely invalidate VideoToolbox & audio converter after draining active processing.
        videoLock.lock()
        if let session = transferSession {
            VTPixelTransferSessionInvalidate(session)
            transferSession = nil
        }
        scaledBuffer = nil
        scaledWidth = 0
        scaledHeight = 0
        packedVideoPayload.removeAll(keepingCapacity: false)
        videoLock.unlock()

        audioLock.lock()
        audioConverter = nil
        audioSrcFormat = nil
        audioInputSampleRate = 0
        audioInputChannels = 0
        audioLock.unlock()

        if notifyFinished && !alreadyFinished {
            finishWithMessage(message ?? "屏幕共享已结束。")
        }
    }

    // MARK: - Video Processing

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        let now = CACurrentMediaTime()
        stateLock.lock()
        let fd = socketFD
        let cfg = config
        let busy = isProcessingVideo
        let minInterval = 0.90 / Double(max(Int(cfg.fps), 10))
        if fd < 0 || finished || busy || (now - lastVideoSentTime) < minInterval {
            stateLock.unlock()
            return
        }
        isProcessingVideo = true
        lastVideoSentTime = now
        stateLock.unlock()

        defer {
            stateLock.lock()
            isProcessingVideo = false
            stateLock.unlock()
        }

        guard let srcPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let srcW = CVPixelBufferGetWidth(srcPixelBuffer)
        let srcH = CVPixelBufferGetHeight(srcPixelBuffer)
        guard srcW > 0, srcH > 0 else { return }

        let orientationRaw = (CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber)?.uint32Value ?? CGImagePropertyOrientation.up.rawValue
        let cgOrientation = CGImagePropertyOrientation(rawValue: orientationRaw) ?? .up
        let rotationDegrees = BroadcastOrientation.clockwiseDegrees(from: cgOrientation)

        let target = BroadcastOrientation.scaledEvenDimensions(
            width: srcW,
            height: srcH,
            maxLongEdge: Int(cfg.maxLongEdge),
            maxShortEdge: Int(cfg.maxShortEdge)
        )

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestampNs: Int64
        if pts.isValid && pts.timescale > 0 {
            timestampNs = Int64(CMTimeGetSeconds(pts) * 1_000_000_000.0)
        } else {
            timestampNs = Int64(CACurrentMediaTime() * 1_000_000_000.0)
        }

        videoLock.lock()
        stateLock.lock()
        let stillOpen = !finished && socketFD == fd
        stateLock.unlock()
        guard stillOpen else {
            videoLock.unlock()
            return
        }

        let nv12Buffer: CVPixelBuffer
        let srcFormat = CVPixelBufferGetPixelFormatType(srcPixelBuffer)
        // Always normalize non-VideoRange NV12 (including FullRange) via VTPixelTransferSession to preserve luminance accuracy.
        let isAlreadyTargetVideoRangeNV12 = (srcW == target.width && srcH == target.height) &&
            (srcFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        if isAlreadyTargetVideoRangeNV12 {
            nv12Buffer = srcPixelBuffer
        } else {
            guard let dst = ensureScaledNV12BufferLocked(width: target.width, height: target.height),
                  let session = ensureTransferSessionLocked(),
                  VTPixelTransferSessionTransferImage(session, from: srcPixelBuffer, to: dst) == noErr else {
                videoLock.unlock()
                return
            }
            nv12Buffer = dst
        }

        let packedOK = packNV12FrameLocked(
            nv12Buffer,
            width: target.width,
            height: target.height,
            rotationDegrees: rotationDegrees,
            timestampNs: timestampNs
        )
        guard packedOK else {
            videoLock.unlock()
            return
        }

        writeLock.lock()
        stateLock.lock()
        let activeFD = (socketFD == fd && !finished) ? fd : -1
        stateLock.unlock()
        let ok = activeFD >= 0 && BroadcastSocketIO.sendPacket(fd: activeFD, type: .videoFrame, payload: packedVideoPayload)
        writeLock.unlock()
        videoLock.unlock()

        if !ok {
            tearDown(notifyFinished: true, message: "与 VoiceDesk 的录屏连接已断开。")
        }
    }

    private func ensureTransferSessionLocked() -> VTPixelTransferSession? {
        if let existing = transferSession { return existing }
        var created: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created) == noErr,
              let session = created else { return nil }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
        transferSession = session
        return session
    }

    private func ensureScaledNV12BufferLocked(width: Int, height: Int) -> CVPixelBuffer? {
        if let existing = scaledBuffer, scaledWidth == width, scaledHeight == height {
            return existing
        }
        var created: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let buf = created else { return nil }
        scaledBuffer = buf
        scaledWidth = width
        scaledHeight = height
        return buf
    }

    private func packNV12FrameLocked(_ pixelBuffer: CVPixelBuffer, width: Int, height: Int,
                                     rotationDegrees: UInt16, timestampNs: Int64) -> Bool {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return false }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            return false
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let uvHeight = height / 2
        let yLen = width * height
        let uvLen = width * uvHeight
        let totalLen = BroadcastIPC.videoMetaSize + yLen + uvLen
        guard totalLen <= BroadcastIPC.maxPayloadBytes else { return false }

        if packedVideoPayload.count != totalLen {
            packedVideoPayload = Data(count: totalLen)
        }

        packedVideoPayload.withUnsafeMutableBytes { raw in
            guard let dst = raw.baseAddress else { return }
            let wBE = UInt16(width).bigEndian
            let hBE = UInt16(height).bigEndian
            let rBE = rotationDegrees.bigEndian
            let tsBE = timestampNs.bigEndian
            let yLenBE = UInt32(yLen).bigEndian
            let uvLenBE = UInt32(uvLen).bigEndian

            withUnsafeBytes(of: wBE) { dst.copyMemory(from: $0.baseAddress!, byteCount: 2) }
            withUnsafeBytes(of: hBE) { dst.advanced(by: 2).copyMemory(from: $0.baseAddress!, byteCount: 2) }
            withUnsafeBytes(of: rBE) { dst.advanced(by: 4).copyMemory(from: $0.baseAddress!, byteCount: 2) }
            withUnsafeBytes(of: tsBE) { dst.advanced(by: 6).copyMemory(from: $0.baseAddress!, byteCount: 8) }
            withUnsafeBytes(of: yLenBE) { dst.advanced(by: 14).copyMemory(from: $0.baseAddress!, byteCount: 4) }
            withUnsafeBytes(of: uvLenBE) { dst.advanced(by: 18).copyMemory(from: $0.baseAddress!, byteCount: 4) }

            let yDst = dst.advanced(by: BroadcastIPC.videoMetaSize)
            if yStride == width {
                yDst.copyMemory(from: yBase, byteCount: yLen)
            } else {
                for row in 0..<height {
                    yDst.advanced(by: row * width).copyMemory(from: yBase.advanced(by: row * yStride), byteCount: width)
                }
            }

            let uvDst = yDst.advanced(by: yLen)
            if uvStride == width {
                uvDst.copyMemory(from: uvBase, byteCount: uvLen)
            } else {
                for row in 0..<uvHeight {
                    uvDst.advanced(by: row * width).copyMemory(from: uvBase.advanced(by: row * uvStride), byteCount: width)
                }
            }
        }
        return true
    }

    // MARK: - App Audio Processing (handles Big-Endian Int16 / Float32 / 44.1kHz -> 48kHz Stereo LE Int16)

    private func handleAppAudioSample(_ sampleBuffer: CMSampleBuffer) {
        stateLock.lock()
        let fd = socketFD
        let shareAudio = config.shareAudio && !finished
        stateLock.unlock()
        guard fd >= 0, shareAudio else { return }

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate >= 8000,
              asbd.mSampleRate <= 96000,
              asbd.mChannelsPerFrame >= 1,
              asbd.mChannelsPerFrame <= 2 else {
            return
        }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0, frameCount <= 16384 else { return }

        var neededSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard neededSize > 0 else { return }

        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let retainedBlock = blockBuffer else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = Int(asbd.mChannelsPerFrame)
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        let expectedTightBytesPerSample = Int(asbd.mBitsPerChannel) / 8
        guard expectedTightBytesPerSample == 2 || expectedTightBytesPerSample == 4 else { return }
        let expectedFrameStride = isNonInterleaved ? expectedTightBytesPerSample : (expectedTightBytesPerSample * channels)
        guard bytesPerFrame == 0 || bytesPerFrame == expectedFrameStride else { return }

        // Acquire audioLock only for conversion, and release BEFORE socket send / tearDown to prevent lock recursion deadlock.
        let payloadToSend: Data? = {
            audioLock.lock()
            defer { audioLock.unlock() }

            stateLock.lock()
            let stillActive = !finished && socketFD == fd && config.shareAudio
            stateLock.unlock()
            guard stillActive else { return nil }

            if audioSrcFormat == nil || audioInputSampleRate != asbd.mSampleRate || audioInputChannels != asbd.mChannelsPerFrame {
                audioInputSampleRate = asbd.mSampleRate
                audioInputChannels = asbd.mChannelsPerFrame
                audioSrcFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: asbd.mSampleRate,
                    channels: asbd.mChannelsPerFrame,
                    interleaved: false
                )
                if let srcFmt = audioSrcFormat {
                    audioConverter = AVAudioConverter(from: srcFmt, to: targetAudioFormat)
                } else {
                    audioConverter = nil
                }
            }
            guard let srcFormat = audioSrcFormat,
                  let converter = audioConverter else {
                return nil
            }

            return withExtendedLifetime(retainedBlock) {
                let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
                let validFrames: Int
                if isNonInterleaved {
                    guard buffers.count >= channels else { return nil }
                    var minFrames = frameCount
                    for ch in 0..<channels {
                        guard buffers[ch].mData != nil else { return nil }
                        minFrames = min(minFrames, Int(buffers[ch].mDataByteSize) / expectedTightBytesPerSample)
                    }
                    validFrames = minFrames
                } else {
                    guard let first = buffers.first, first.mData != nil else { return nil }
                    validFrames = min(frameCount, Int(first.mDataByteSize) / (expectedTightBytesPerSample * channels))
                }
                guard validFrames > 0 else { return nil }

                guard let srcPCM = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(validFrames)),
                      let dstFloatChannels = srcPCM.floatChannelData else {
                    return nil
                }
                srcPCM.frameLength = AVAudioFrameCount(validFrames)

                if isFloat && asbd.mBitsPerChannel == 32 {
                    if isNonInterleaved {
                        for ch in 0..<channels {
                            let src = buffers[ch].mData!
                            let dst = dstFloatChannels[ch]
                            if isBigEndian {
                                let u32 = src.assumingMemoryBound(to: UInt32.self)
                                for i in 0..<validFrames { dst[i] = Float(bitPattern: UInt32(bigEndian: u32[i])) }
                            } else {
                                dst.update(from: src.assumingMemoryBound(to: Float.self), count: validFrames)
                            }
                        }
                    } else {
                        let src = buffers[0].mData!
                        if isBigEndian {
                            let u32 = src.assumingMemoryBound(to: UInt32.self)
                            for i in 0..<validFrames {
                                for ch in 0..<channels {
                                    dstFloatChannels[ch][i] = Float(bitPattern: UInt32(bigEndian: u32[i * channels + ch]))
                                }
                            }
                        } else {
                            let f32 = src.assumingMemoryBound(to: Float.self)
                            for i in 0..<validFrames {
                                for ch in 0..<channels {
                                    dstFloatChannels[ch][i] = f32[i * channels + ch]
                                }
                            }
                        }
                    }
                } else if !isFloat && asbd.mBitsPerChannel == 16 {
                    let scale: Float = 1.0 / 32768.0
                    if isNonInterleaved {
                        for ch in 0..<channels {
                            let i16 = buffers[ch].mData!.assumingMemoryBound(to: Int16.self)
                            let dst = dstFloatChannels[ch]
                            for i in 0..<validFrames {
                                let sample = isBigEndian ? Int16(bigEndian: i16[i]) : i16[i]
                                dst[i] = Float(sample) * scale
                            }
                        }
                    } else {
                        let i16 = buffers[0].mData!.assumingMemoryBound(to: Int16.self)
                        for i in 0..<validFrames {
                            for ch in 0..<channels {
                                let rawVal = i16[i * channels + ch]
                                let sample = isBigEndian ? Int16(bigEndian: rawVal) : rawVal
                                dstFloatChannels[ch][i] = Float(sample) * scale
                            }
                        }
                    }
                } else {
                    return nil
                }

                let ratio = 48000.0 / asbd.mSampleRate
                let outCap = max(16, AVAudioFrameCount(ceil(Double(validFrames) * ratio)) + 32)
                guard let dstPCM = AVAudioPCMBuffer(pcmFormat: targetAudioFormat, frameCapacity: outCap) else { return nil }

                var provided = false
                var convError: NSError?
                let convStatus = converter.convert(to: dstPCM, error: &convError) { _, outStatus in
                    if provided {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    provided = true
                    outStatus.pointee = .haveData
                    return srcPCM
                }
                guard convError == nil,
                      (convStatus == .haveData || convStatus == .inputRanDry),
                      dstPCM.frameLength > 0,
                      let int16Data = dstPCM.int16ChannelData?[0] else {
                    return nil
                }

                let byteCount = Int(dstPCM.frameLength) * 2 * MemoryLayout<Int16>.size
                var payload = Data(capacity: 6 + byteCount)
                var srBE = UInt32(48000).bigEndian
                var chBE = UInt16(2).bigEndian
                payload.append(Data(bytes: &srBE, count: 4))
                payload.append(Data(bytes: &chBE, count: 2))
                payload.append(UnsafeBufferPointer(start: UnsafeRawPointer(int16Data).assumingMemoryBound(to: UInt8.self), count: byteCount))
                return payload
            }
        }()

        guard let payload = payloadToSend else { return }

        writeLock.lock()
        stateLock.lock()
        let activeFD = (socketFD == fd && !finished) ? fd : -1
        stateLock.unlock()
        let ok = activeFD >= 0 && BroadcastSocketIO.sendPacket(fd: activeFD, type: .audioApp, payload: payload)
        writeLock.unlock()

        if !ok {
            tearDown(notifyFinished: true, message: "与 VoiceDesk 的录屏连接已断开。")
        }
    }
}
