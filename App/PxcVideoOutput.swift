import CoreImage
import Foundation
import VideoToolbox

/// EasyConn/PXC 视频输出规格（10920/10921/10922）。
/// 春风、豪爵等使用同一套 PXC 视频通道的车型共用这个类型；品牌预设放在
/// `CfmotoPresets`，UFR 等车型通过 `MotorcycleProfile.pxcProfile` 提供参数。
struct PxcProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int
    let label: String

    var discoversEasyConn = false
    var pxcVariant: PxcConnection.Variant = .standard
    /// 覆盖探测/身份回包里的 packageName（部分亿连车机只认特定包名）。
    /// UFR150VVL 用 com.steelmate.hjcnmoto。
    var packageOverride: String? = nil
    /// 春风 5 寸按协商帧率换算码率/帧率；UFR 等固定规格车型保持 false。
    var scalesBitrateWithFPS = false
    var usesNegotiatedFPS = false
    /// 车型需要「未知偶数命令回空确认」时开启（UFR150VVL 实测必需）。
    var acksUnknownCommands = false
    /// 选择输出对象/队列时用这个标签，**不要**用 `==` 比较整份 profile：
    /// 参数相同的车型会相等，但它们的会话与队列不能共用。
    var sink: Sink = .generic

    enum Sink: Equatable { case generic, cfmotoFiveInch, cfmotoSixInch }

    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var sourceFPS: Int { max(30, fps) }
    var title: String { "\(width)×\(height)" }

    /// 极核 AE2 逻辑：只保证偶数，不按 16 对齐。
    /// 800×386 → 800×386，1024×515 → 1024×516。
    var pxcWidth: Int { width & ~1 }
    var pxcHeight: Int { height % 2 == 0 ? height : height + 1 }

    /// 极核码率公式：2.5 Mbit/s @25 FPS，按协商帧率线性换算。
    static func bitrate(for fps: Int) -> Int { 2_500_000 * max(1, fps) / 25 }
}

/// 春风仪表预设。5 寸 / 6.2 寸共用地址与端口，只有画面规格不同。
/// 只有 5 寸跟协商结果走（帧率与码率），6.2 寸仍固定 30 FPS / 4.5 Mbit/s。
enum CfmotoPresets {
    static let fiveInch = PxcProfile(width: 800, height: 386, fps: 25, bitrate: 2_500_000,
                                     label: "春风 5 寸", scalesBitrateWithFPS: true, usesNegotiatedFPS: true,
                                     sink: .cfmotoFiveInch)
    static let sixInch = PxcProfile(width: 1024, height: 515, fps: 30, bitrate: 4_500_000,
                                    label: "春风 6.2 寸",
                                    sink: .cfmotoSixInch)
}

/// EasyConn/PXC 视频输出：把 CarPlay 的 H.264 解回像素，缩放成仪表尺寸重新编码，
/// 再按仪表逐帧请求（10920/10921/10922）送过去。
/// 握手、身份、SN 校验、媒体配置全部由 PxcConnection 负责。
final class PxcVideoOutput {
    private let queue: DispatchQueue
    private var session: Session?

    init(name: String) {
        queue = DispatchQueue(label: "CarWithin.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo, profile: PxcProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void, onGiveUp: (() -> Void)? = nil) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           phone: phone, profile: profile,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe, onGiveUp: onGiveUp)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let profile: PxcProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        let onGiveUp: (() -> Void)?
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var receivedFrames = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private let localAddress: String
        private let targetAddress: String
        private let phone: TailingPhoneInfo
        private var encodeWidth: Int
        private var encodeHeight: Int
        /// 极核逻辑：帧率、码率不写死，跟仪表协商结果走。
        /// 协商前用 profile 的默认值（5 寸 25 FPS / 2.5 Mbit/s），协商后用仪表报的 fps 换算。
        private var effectiveFps: Int
        private var effectiveBitrate: Int
        private var connection: PxcConnection?
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var scaledBuffer: CVPixelBuffer?
        private var scaledBufferSize = (0, 0)
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        /// 待送出的画面：只保留最新解码帧，和 1.1.9 / 上游 `CfmotoOutput` 一致。
        /// 仪表是逐帧拉取，积压的旧帧只会让画面越拖越旧；真积压时直接换最新帧，
        /// 不丢整队、不重新要 IDR（那会让仪表在一次抖动里连续等关键帧）。
        private var latest: CVPixelBuffer?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, phone: TailingPhoneInfo,
             profile: PxcProfile, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void, onGiveUp: (() -> Void)? = nil) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phone = phone
            self.profile = profile
            self.encodeWidth = profile.pxcWidth
            self.encodeHeight = profile.pxcHeight
            self.effectiveFps = profile.fps
            self.effectiveBitrate = profile.bitrate
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            self.onGiveUp = onGiveUp
        }

        func start() {
            report("正在连接\(profile.label)仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var retryAttempt = 0
                let retryDelays = [1.5, 3.0, 5.0]
                var disconnectedSince: TimeInterval?
                let identityProvider: () throws -> TailingIdentity =
                    profile.pxcVariant == .ns150la ? NS150LAIdentity.load : TailingIdentity.load
                while active {
                    var attemptAddress = localAddress
                    if profile.pxcVariant.usesWakeProbe, let since = disconnectedSince {
                        if reconnectExpired(since: since) { break }
                        guard let current = PxcConnection.ns150laRetryAddress(
                            initial: localAddress, current: ReceiverConfiguration.wifiIPv4Address()) else {
                            report("等待重新连接仪表 Wi-Fi…")
                            sleepWhileActive(retryDelays[0])
                            continue
                        }
                        attemptAddress = current
                    }
                    let conn = PxcConnection(localIP: attemptAddress, targetIP: targetAddress,
                                             phone: phone, dashboard: profile.label,
                                             identityProvider: identityProvider,
                                             discoversEasyConn: profile.discoversEasyConn,
                                             variant: profile.pxcVariant,
                                             packageOverride: profile.packageOverride,
                                             acksUnknownCommands: profile.acksUnknownCommands, log: onLog)
                    guard installConnection(conn) else { break }
                    let respondsToEveryPull = profile.pxcVariant.respondsToEveryPull
                    do {
                        try conn.start()
                        guard active else { break }
                        let size = conn.mediaSize
                        queue.sync {
                            encodeWidth = size.width
                            encodeHeight = size.height
                            // 极核逻辑：用仪表报的 fps，码率按 2.5 Mbit/s @25 FPS 线性换算。
                            // 例：仪表报 25 → 2.5 Mbit/s，报 30 → 3.0 Mbit/s。
                            effectiveFps = profile.usesNegotiatedFPS ? size.fps : profile.fps
                            effectiveBitrate = profile.scalesBitrateWithFPS ? PxcProfile.bitrate(for: size.fps) : profile.bitrate
                            encoder?.invalidate()
                            encoder = nil
                            lastKeyframe = -.infinity
                        }
                        onLog("\(profile.label)协商尺寸 \(size.width)×\(size.height)@\(size.fps)，编码 \(effectiveFps) FPS / \(String(format: "%.1f", Double(effectiveBitrate) / 1_000_000)) Mbit/s")
                        report("仪表已连接，等待 CarPlay 画面…")
                        var first = true
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        let waivablePullDelay = profile.pxcVariant.waivesPullDelay
                        let interval = 1.0 / Double(effectiveFps)
                        while active {
                            try conn.checkHealth()
                            if respondsToEveryPull { try conn.waitForH264Request() }
                            let ready = queue.sync { latest != nil }
                            if waivablePullDelay {
                                if !ready {
                                    try conn.sendEmptyFrame()
                                    continue
                                }
                                while active {
                                    try conn.checkHealth()
                                    let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                                    if remaining <= 0 { break }
                                    Thread.sleep(forTimeInterval: min(remaining, 0.02))
                                }
                                guard active else { break }
                                let now = ProcessInfo.processInfo.systemUptime
                                nextFrame = (now - nextFrame > interval) ? (now + interval) : (nextFrame + interval)
                            } else {
                                let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                                if !ready || remaining > 0 {
                                    if respondsToEveryPull {
                                        try conn.sendEmptyFrame()
                                    } else {
                                        Thread.sleep(forTimeInterval: ready ? min(remaining, 0.04) : 0.05)
                                    }
                                    continue
                                }
                                if !respondsToEveryPull { try conn.waitForH264Request() }
                                nextFrame = ProcessInfo.processInfo.systemUptime + interval
                            }
                            guard active else { break }
                            let result = queue.sync { () -> H264EncodedFrame? in
                                guard active, let image = latest else { return nil }
                                return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                            }
                            guard let result else {
                                if respondsToEveryPull { try conn.sendEmptyFrame(); continue }
                                // 其余车型保留原样：最多等 3 秒重建编码器，等不到才判失败重连。
                                var recovered: H264EncodedFrame?
                                for _ in 0..<60 where active && recovered == nil {
                                    try conn.checkHealth()
                                    Thread.sleep(forTimeInterval: 0.05)
                                    recovered = queue.sync {
                                        guard let image = latest else { return nil }
                                        return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                                guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                                try conn.sendH264(recovered.data, keyframe: recovered.isKeyframe)
                                retryAttempt = 0; disconnectedSince = nil
                                first = false
                                report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                                continue
                            }
                            try conn.sendH264(result.data, keyframe: result.isKeyframe)
                            retryAttempt = 0; disconnectedSince = nil
                            first = false
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                        }
                    } catch {
                        if active {
                            if profile.discoversEasyConn && !respondsToEveryPull {
                                onLog("\(profile.label)输出失败：\(error.localizedDescription)")
                                break
                            }
                            let now = ProcessInfo.processInfo.systemUptime
                            if disconnectedSince == nil { disconnectedSince = now }
                            clearConnection(conn)
                            conn.close()
                            if let since = disconnectedSince, reconnectExpired(since: since, now: now) { break }
                            let delay = retryDelays[min(retryAttempt, retryDelays.count - 1)]
                            retryAttempt += 1
                            onLog("\(profile.label)输出中断（\(error.localizedDescription)），\(String(format: "%.1f", delay)) 秒后自动重连（第 \(retryAttempt) 次）")
                            report("\(profile.label)断开，正在重连…")
                            sleepWhileActive(delay)
                            continue
                        }
                    }
                    clearConnection(conn)
                    conn.close()
                }
                closeCurrentConnection()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        private func reconnectExpired(since: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            guard now - since >= 180 else { return false }
            onLog("\(profile.label)连续 3 分钟无法连接仪表，已自动停止以节省后台资源")
            report("\(profile.label)持续连接失败，已自动停止")
            onGiveUp?()
            return true
        }

        private func installConnection(_ next: PxcConnection) -> Bool {
            let previous: PxcConnection? = lock.withLock {
                guard !cancelled else { return nil }
                let old = connection
                connection = next
                return old
            }
            previous?.close()
            return active
        }

        private func clearConnection(_ target: PxcConnection) {
            lock.withLock {
                if connection === target { connection = nil }
            }
        }

        private func closeCurrentConnection() {
            let current = lock.withLock { () -> PxcConnection? in
                let old = connection
                connection = nil
                return old
            }
            current?.close()
        }

        private func sleepWhileActive(_ seconds: TimeInterval) {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while active {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                Thread.sleep(forTimeInterval: min(remaining, 0.05))
            }
        }

        func cancel() {
            let current = lock.withLock { () -> PxcConnection? in
                cancelled = true
                let old = connection
                connection = nil
                return old
            }
            current?.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            var firstFrame = false
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                receivedFrames += 1
                if receivedFrames == 1 { firstFrame = true }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if firstFrame { onLog("\(profile.label) 已收到 CarPlay 视频帧（首帧 \(data.count) 字节，关键帧=\(keyframe)）") }
            // 与上游一致：积压时只丢「后续帧」并要一个 IDR（`skipping` 已在上面置位），
            // 不清空已解出的 latest、也不把解码器打回等 IDR——那会把当前画面一起丢掉。
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            autoreleasepool {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
                        decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                        waitingForIDR = false
                    }
                    guard let decoder, !picture.isEmpty else { return }
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image { latest = image }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure("解码", error)
                    requestKeyframe()
                }
            }
        }

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            autoreleasepool {
                do {
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        let level = profile.pxcVariant == .ns150la ? kVTProfileLevel_H264_Baseline_3_1 : kVTProfileLevel_H264_Baseline_AutoLevel
                        encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                                  fps: effectiveFps, bitrate: effectiveBitrate, profileLevel: level) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                    try encoder.encode(try fittedImage(image), presentationTime: stamp,
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure("编码", error)
                    return nil
                }
            }
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            let buffer: CVPixelBuffer
            if let existing = scaledBuffer, scaledBufferSize == (width, height) {
                buffer = existing
            } else {
                var created: CVPixelBuffer?
                let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                                 [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
                guard status == kCVReturnSuccess, let created else {
                    throw ConfigurationError("无法分配\(profile.label)缩放画面（\(status)）")
                }
                scaledBuffer = created
                scaledBufferSize = (width, height)
                buffer = created
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog("\(profile.label)\(stage)恢复：\(error.localizedDescription)") }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            closeCurrentConnection()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            scaledBuffer = nil
            scaledBufferSize = (0, 0)
            latest = nil
        }
    }
}
