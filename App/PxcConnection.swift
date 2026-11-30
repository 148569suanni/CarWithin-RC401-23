import Foundation

/// 春风 CFMOTO 仪表（MotoPlay / EasyConn / PXC）会话。
///
/// 拓扑和台铃/极核不同，是官方 APP 实车抓包确认的那一套：
/// 1. 手机是服务端，监听 10920（视频）/10921（媒体）/10922（控制）；
/// 2. 手机向 仪表:10930 发一次探测帧（0x70000010），仪表回 {"status":true} 后手机主动断开；
/// 3. 仪表反过来连回手机的三个端口，在 10922 上驱动控制握手（通道选择、身份、SN 校验）；
/// 4. 10921 上仪表下发采集配置与开流请求，10920 上仪表用 114 逐帧"拉"裸 H.264。
final class PxcConnection: @unchecked Sendable {
    enum Variant: Equatable {
        case standard, ns150la

        var packageName: String? { self == .ns150la ? "com.sundirohonda.app" : nil }
    }

    struct MediaSize: Equatable {
        let width: Int
        let height: Int
        let fps: Int
    }

    private enum Port {
        static let video: UInt16 = 10920
        static let media: UInt16 = 10921
        static let control: UInt16 = 10922
        static let probe: UInt16 = 10930
    }

    /// NS150LA 唤醒探测的重发间隔（秒）。
    private static let wakeProbeInterval: TimeInterval = 2

    /// 一轮会话等待仪表回连并完成协商的总窗口（秒），与 waitForNegotiation 的超时一致。
    private static let negotiationTimeout: TimeInterval = 20

    private enum Command {
        static let channelControl: UInt32 = 0x10000
        static let channelData: UInt32 = 0x20000
        static let clientInfo: UInt32 = 0x10010
        static let phoneCapabilities: UInt32 = 0x10040
        static let querySpeed: UInt32 = 0x10690
        static let checkSN: UInt32 = 0x103e0
        static let serialResult: UInt32 = 0x201c0
        static let queryStatus: UInt32 = 0x10430
        static let queryTime: UInt32 = 0x10450
        static let updateNotice: UInt32 = 0x104a0
        static let queryWeather: UInt32 = 0x10630
        static let heartbeat: UInt32 = 0x70000000
        static let probe: UInt32 = 0x70000010
        static let probeAck: UInt32 = 0x70000011

        static let configCapture: UInt16 = 16
        static let getVersion: UInt16 = 48
        static let mediaHeartbeat: UInt16 = 64
        static let configExtend: UInt16 = 96
        static let dataStart: UInt16 = 112
        static let dataNext: UInt16 = 114
    }

    private let localIP: String
    private var targetIP: String
    private var probePort: UInt16 = Port.probe
    private var discoveryPackage: String?
    private let discoversEasyConn: Bool
    private let variant: Variant
    private let phone: TailingPhoneInfo
    private let dashboard: String
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var closed = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var video: TailingSocket?
    private var configured = false
    private var mediaStarted = false
    private var pendingFrameRequests = 0
    private var negotiated = MediaSize(width: 800, height: 384, fps: 30)
    private var framesSent = 0
    /// 已回连并正在服务的通道端口。NS150LA 用它判断 10930 唤醒探测还有没有必要，
    /// 以及重连时能否直接复用主控（10922）会话。
    private var connectedPorts: Set<UInt16> = []
    /// 最近一次 10930 唤醒探测的失败原因；只用于把日志里的"探测失败"和"会话内部异常"分开。
    private var wakeProbeFailure: Error?
    /// 本轮周期性唤醒探测已发起的累计次数（含成功那一次）。
    private var wakeProbeAttempts = 0

    init(localIP: String, targetIP: String, phone: TailingPhoneInfo, dashboard: String,
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         discoversEasyConn: Bool = false,
         variant: Variant = .standard,
         log: @escaping (String) -> Void) {
        self.discoversEasyConn = discoversEasyConn
        self.variant = variant
        self.localIP = localIP
        self.targetIP = targetIP
        self.phone = phone
        self.dashboard = dashboard
        self.identityProvider = identityProvider
        self.log = log
    }

    /// 仪表在媒体配置里要求的实际编码尺寸（已按 16 对齐）。
    var mediaSize: MediaSize {
        condition.lock(); defer { condition.unlock() }
        return negotiated
    }

    /// 由本机 IP 推出来的仪表网关地址：春风仪表热点固定把仪表放在网关（.1）。
    static func gateway(for localIP: String) -> String? {
        var parts = localIP.split(separator: ".").map(String.init)
        guard parts.count == 4, Int(parts[3]) != nil else { return nil }
        parts[3] = "1"
        return parts.joined(separator: ".")
    }

    struct CaptureConfiguration {
        let size: MediaSize
        let reportedFPS: UInt32?
        let encoder: UInt32
        let extensionFlag: UInt8?

        var replyPayload: Data {
            var payload = Data()
            payload.appendLE(encoder)
            payload.appendLE(UInt16(size.width))
            payload.appendLE(UInt16(size.height))
            if let extensionFlag { payload.append(extensionFlag) }
            return payload
        }
    }

    static func captureConfiguration(_ body: Data, variant: Variant = .standard) throws -> CaptureConfiguration {
        // The fork accepts older short configurations and unspecified FPS (zero).
        // Encoding is a peer protocol field, not a proven 0/2-only enumeration.
        guard body.count >= 4 else { throw TailingError.protocolFailure("仪表媒体配置缺少完整尺寸") }
        let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
        guard (240...1920).contains(width), (240...1080).contains(height) else {
            throw TailingError.protocolFailure("仪表媒体尺寸超出安全范围：\(width)×\(height)")
        }
        let reportedFPS = body.count >= 8 ? body.uint32LE(4) : nil
        let fps = reportedFPS.flatMap { (1...60).contains($0) ? Int($0) : nil } ?? (width == 800 && height == 386 ? 25 : 30)
        let encoder = body.count >= 12 ? body.uint32LE(8) : 2
        let honda = variant == .ns150la
        return CaptureConfiguration(size: MediaSize(width: width & ~1, height: height % 2 == 0 ? height : height + 1, fps: fps),
            reportedFPS: reportedFPS, encoder: honda ? 3 : (encoder == 0 ? 2 : encoder),
            extensionFlag: honda ? nil : (body.count >= 30 ? body[body.startIndex + 29] : 0))
    }

    static func validatedMediaSize(_ body: Data) throws -> MediaSize {
        try captureConfiguration(body).size
    }

    func start() throws {
        // NS150LA：主控通道 10922 还在服务时，仪表不会再接受 10930 探测（连接被拒 61），
        // 此时直接复用现有会话，避免"探测失败 → 掐断会话 → 再探测"的死循环。
        if variant == .ns150la, hasLiveSession {
            log("\(dashboard) 主控通道 \(Port.control) 仍在线，跳过监听与 \(Port.probe) 唤醒探测，直接复用现有会话")
            try waitForNegotiation()
            return
        }
        if discoversEasyConn {
            // The NS150LA hotspot uses the fixed PXC probe port without mDNS.
            if variant == .standard, let endpoint = EasyConnDiscovery.find(expected: targetIP.isEmpty ? nil : targetIP) {
                targetIP = endpoint.address; probePort = endpoint.port; discoveryPackage = endpoint.package
                log("EasyConn mDNS：\(endpoint.address):\(endpoint.port)，\(endpoint.package)")
            } else {
                if targetIP.isEmpty { targetIP = Self.gateway(for: localIP) ?? "" }
                log("EasyConn 未发现 mDNS，尝试用户地址/网关的 10930 完整握手；失败不会视为已找到仪表")
            }
            guard !targetIP.isEmpty, targetIP != localIP else { throw TailingError.protocolFailure("未找到仪表地址") }
        }
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()

        var listeners: [(UInt16, TailingSocket)] = []
        for port in [Port.control, Port.media, Port.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("\(dashboard) TCP 已监听 \(localIP):\(Port.control)/\(Port.media)/\(Port.video)，正在探测仪表")

        if variant == .ns150la, hasAnyLiveChannel {
            // 三条通道里已经有通道回连上了，说明仪表已经被唤醒，不必再探测。
            log("\(dashboard) 已有通道回连，跳过 \(Port.probe) 唤醒探测")
        } else if variant == .ns150la {
            // 唤醒探测改为后台周期性重发：不再在 start() 里连发 4 次后就静默等 20 秒。
            // 探测失败只记日志，不抛错、不断链，start() 立即进入等待协商。
            startPeriodicWakeProbe()
        } else {
            try probe()
        }

        try waitForNegotiation()
    }

    /// 等待仪表回连并完成媒体协商；超时时把"唤醒探测失败"与"协商未完成"分开报告。
    private func waitForNegotiation() throws {
        let deadline = Date().addingTimeInterval(Self.negotiationTimeout)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (huid == nil || !configured || !mediaStarted || video == nil) {
            if !condition.wait(until: deadline) {
                // 超时前把三项关键状态打出来：哪条通道回连过、媒体是否已开流、视频通道是否就位。
                let portsText = connectedPorts.isEmpty ? "无" : connectedPorts.sorted().map { String($0) }.joined(separator: ",")
                let videoText = video == nil ? "未建立" : "已建立"
                let huidText = huid == nil ? "未确认" : "已确认"
                log("\(dashboard) 等待协商超时（\(Int(Self.negotiationTimeout)) 秒）：connectedPorts=[\(portsText)]，mediaStarted=\(mediaStarted)，video=\(videoText)，configured=\(configured)，huid=\(huidText)，唤醒探测累计 \(wakeProbeAttempts) 次")
                if let probeFailure = wakeProbeFailure {
                    throw TailingError.timeout("会话未建立：唤醒探测失败（\(probeFailure.localizedDescription)），请确认仪表停在「手机互联」页面并退出官方投屏")
                }
                throw TailingError.timeout("仪表未完成媒体协商，请确认仪表停在「手机互联」页面并退出官方投屏")
            }
        }
        try checkLocked()
        log("\(dashboard) 媒体协商完成，\(negotiated.width)×\(negotiated.height)@\(negotiated.fps)，等待仪表逐帧请求")
    }

    private func probe() throws {
        var lastError: Error?
        for attempt in 1...4 {
            do {
                let socket = try TailingSocket.create()
                defer { socket.close() }
                try socket.connect(localIP: localIP, remoteIP: targetIP, port: probePort, timeout: 3)
                let body = try TailingProtocol.json(["phoneType": "Android", "packageName": variant.packageName ?? discoveryPackage ?? phone.package])
                try socket.write(TailingProtocol.control(Command.probe, payload: body))
                let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 4) }
                let text = String(data: reply.payload, encoding: .utf8) ?? ""
                log("\(dashboard) 探测#\(attempt) ← 0x\(String(format: "%08x", reply.command)) \(text)")
                guard reply.command == Command.probeAck, try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
                    throw TailingError.protocolFailure("仪表拒绝了投屏探测：\(text)")
                }
                log("\(dashboard) 仪表同意投屏，正在等它回连 \(Port.control)/\(Port.media)/\(Port.video)")
                return
            } catch {
                lastError = error
                let probeLabel = variant == .ns150la ? "唤醒探测" : "探测"
                log("\(dashboard) \(probeLabel)仪表\(targetIP):\(Port.probe) 第 \(attempt) 次失败：\(error.localizedDescription)")
                if let tailing = error as? TailingError, case .system(_, let code) = tailing, code == EPERM {
                    log("系统拒绝访问局域网（EPERM）。请到 iPhone「设置 → 隐私与安全性 → 本地网络」把 CarWithin 打开后重试。")
                }
                if attempt < 4 { Thread.sleep(forTimeInterval: 1.2) }
            }
        }
        throw lastError ?? TailingError.timeout("探测仪表")
    }

    /// 单次 NS150LA 唤醒探测：成功返回（仪表已同意投屏），失败抛错由调用方记日志。
    private func wakeProbeOnce(attempt: Int) throws {
        let socket = try TailingSocket.create()
        defer { socket.close() }
        try socket.connect(localIP: localIP, remoteIP: targetIP, port: probePort, timeout: 2)
        let body = try TailingProtocol.json(["phoneType": "Android", "packageName": variant.packageName ?? discoveryPackage ?? phone.package])
        try socket.write(TailingProtocol.control(Command.probe, payload: body))
        let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 2) }
        let text = String(data: reply.payload, encoding: .utf8) ?? ""
        log("\(dashboard) 唤醒探测#\(attempt) ← 0x\(String(format: "%08x", reply.command)) \(text)")
        guard reply.command == Command.probeAck, try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
            throw TailingError.protocolFailure("仪表拒绝了投屏探测：\(text)")
        }
        log("\(dashboard) 仪表同意投屏，正在等它回连 \(Port.control)/\(Port.media)/\(Port.video)")
    }

    /// NS150LA：在整个等待协商期间每 2 秒重发一次 10930 唤醒探测，直到通道建立或本轮窗口结束。
    ///
    /// 旧实现只在 start() 里连发 4 次（约 6 秒），探测相位被锁死在 iAP2 刚结束的那一小段窗口，
    /// 仪表若晚于该窗口才进入可唤醒态就永远探不到（表现为每轮 27 秒、10930 全程失败）。
    /// 这里把探测摊到整个窗口，仪表任何时候进入可唤醒态都能被撞上；任一通道出现立即停止。
    private func startPeriodicWakeProbe() {
        condition.lock()
        wakeProbeAttempts = 0
        let alreadyConnected = !connectedPorts.isEmpty
        let closedNow = closed
        condition.unlock()
        if closedNow {
            log("\(dashboard) 会话已关闭，跳过 \(Port.probe) 唤醒探测")
            return
        }
        if alreadyConnected {
            log("\(dashboard) 已有通道回连，跳过 \(Port.probe) 唤醒探测")
            return
        }
        log("\(dashboard) 开始周期性 \(Port.probe) 唤醒探测：每 \(Int(Self.wakeProbeInterval)) 秒一次，本轮窗口 \(Int(Self.negotiationTimeout)) 秒，任一通道回连即停止")
        let windowDeadline = Date().addingTimeInterval(Self.negotiationTimeout + Self.wakeProbeInterval)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var attempt = 0
            while true {
                condition.lock()
                let shouldStop = closed || failure != nil || !connectedPorts.isEmpty
                let openPorts = connectedPorts.sorted().map { String($0) }.joined(separator: ",")
                condition.unlock()
                if shouldStop {
                    log("\(dashboard) 唤醒探测停止（累计 \(attempt) 次）：已连接通道 [\(openPorts)]")
                    return
                }
                if Date() > windowDeadline {
                    log("\(dashboard) 唤醒探测达到本轮 \(Int(Self.negotiationTimeout)) 秒窗口上限，累计 \(attempt) 次后停止；等待下一轮重连再试")
                    return
                }
                attempt += 1
                condition.lock()
                wakeProbeAttempts = attempt
                condition.unlock()
                let startedAt = Date()
                do {
                    try wakeProbeOnce(attempt: attempt)
                    return
                } catch {
                    let openNow = connectedPortSnapshot()
                    if !openNow.isEmpty {
                        // 本轮探测还没走完，仪表已经回连成功：这次失败只是撞在仪表切走 10930 之后，
                        // 不该覆盖 wakeProbeFailure，也不该污染失败日志。
                        log("\(dashboard) 唤醒探测第 \(attempt) 次未完成，但通道 [\(openNow)] 已回连，停止探测")
                        return
                    }
                    condition.lock(); wakeProbeFailure = error; condition.unlock()
                    log("\(dashboard) 唤醒探测第 \(attempt) 次失败：\(Self.wakeProbeDetail(error))｜本地 \(localIP) → 目标 \(targetIP):\(probePort)｜已连接通道 [\(openNow)]｜累计 \(attempt) 次")
                    if let tailing = error as? TailingError, case .system(_, let code) = tailing, code == EPERM {
                        log("系统拒绝访问局域网（EPERM）。请到 iPhone「设置 → 隐私与安全性 → 本地网络」把 CarWithin 打开后重试。")
                    }
                }
                // 固定节拍：单次探测耗时不足 2 秒就补足间隔，超时则立刻进入下一次。
                let remain = Self.wakeProbeInterval - Date().timeIntervalSince(startedAt)
                if remain > 0 { Thread.sleep(forTimeInterval: remain) }
            }
        }
    }

    /// 已回连通道的快照文本（空字符串表示还没有通道回连）；调用方不得持有 condition 锁。
    private func connectedPortSnapshot() -> String {
        condition.lock(); defer { condition.unlock() }
        return connectedPorts.sorted().map { String($0) }.joined(separator: ",")
    }

    /// 唤醒探测失败的详细原因：把 errno 数字显式带出来，便于与仪表侧端口状态对账。
    private static func wakeProbeDetail(_ error: Error) -> String {
        if let tailing = error as? TailingError, case .system(let operation, let code) = tailing {
            return "\(tailing.localizedDescription)（errno=\(code)，动作=\(operation)）"
        }
        return error.localizedDescription
    }

    // MARK: - 反向连接

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                log("\(dashboard) ★ 仪表回连 TCP\(port)（来自 \(targetIP)）")
                condition.lock()
                connectedPorts.insert(port)
                condition.broadcast()
                condition.unlock()
                if port == Port.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else {
                        socket.close()
                        // Only NS150LA treats a closed video socket as a session failure.
                        if variant == .ns150la {
                            condition.unlock()
                            continue
                        }
                    }
                    condition.unlock()
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { fail(error) }
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        defer {
            condition.lock()
            connectedPorts.remove(port)
            condition.broadcast()
            condition.unlock()
        }
        do {
            if port == Port.control {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readControl { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try control(socket, request)
                }
            } else {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try media(socket, port: port, request)
                }
            }
        } catch {
            if let tailing = error as? TailingError, case .closed = tailing,
               variant != .ns150la || port != Port.video || isClosed { return }
            if !isClosed { log("\(dashboard) 会话内部异常：TCP\(port) 链路中断（\(error.localizedDescription)）") }
            fail(error)
        }
    }

    // MARK: - 控制面

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        switch request.command {
        case Command.channelControl:
            try reply(socket, request.command, payload: Data())
            if variant == .ns150la { log("\(dashboard) 主控制通道握手 0x00010000 → 0x00010001") }
        case Command.channelData:
            try reply(socket, request.command, payload: Data())
        case Command.clientInfo:
            try clientInfo(socket, request)
        case Command.querySpeed:
            log("\(dashboard) 仪表查询链路速度：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request.command, payload: Data())
        case Command.checkSN:
            try checkSerialNumber(socket, request)
        case Command.heartbeat:
            try reply(socket, request.command, payload: Data())
        case Command.phoneCapabilities where variant == .ns150la,
             Command.queryStatus where variant == .ns150la,
             Command.queryWeather where variant == .ns150la:
            try reply(socket, request.command, payload: Data())
        case Command.updateNotice where variant == .ns150la:
            // Match the instrument's empty acknowledgement without opening an update session.
            try reply(socket, request.command, payload: Data())
            log("\(dashboard) 收到 0x000104a0，已回复空确认 0x000104a1")
        case Command.queryTime where variant == .ns150la:
            try reply(socket, request.command, payload: Self.timePayload())
        default:
            log(String(format: "\(dashboard) 控制通道未命名命令 0x%08x（%d 字节）",
                       request.command, request.payload.count))
        }
    }

    private func clientInfo(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let encoded = String(data: request.payload, encoding: .utf8) ?? ""
        log("\(dashboard) ★ 仪表自报身份：\(encoded.prefix(240))")
        guard let object = try? TailingProtocol.object(request.payload) else {
            log("\(dashboard) 仪表身份不是 JSON，跳过")
            return
        }
        let name = (object["HUName"] ?? object["huName"]).map { "\($0)" } ?? "-"
        guard let huid = (object["HUID"] ?? object["huid"]).map({ "\($0)" }), !huid.isEmpty else {
            throw TailingError.protocolFailure("仪表自报身份缺少 HUID")
        }
        condition.lock(); let identity = self.identity; condition.unlock()
        guard let identity else { throw TailingError.closed }
        let signature = try identity.sign(huid)
        var replyObject: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": identity.phoneID,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOsVersion": phone.systemVersion,
            "phoneOs": variant == .ns150la ? "Android" : "iOS",
            "package": variant.packageName ?? phone.package,
            "versionCode": phone.versionCode,
            "token": 0,
            "pubkey": try identity.publicKey().base64EncodedString(),
            "encryptedHUID": signature.base64EncodedString(),
            "bluetoothName": "CarWithin",
            "supportH264IFrame": true,
            "supportFunction": 0,
            "appVersionFingerPrint": "carwithin"
        ]
        if variant == .ns150la { replyObject["supportFunctionEx"] = 0 }
        try reply(socket, request.command, payload: try TailingProtocol.json(replyObject))
        condition.lock()
        self.huid = huid
        condition.broadcast()
        condition.unlock()
        let channel = object["channel"].map { "\($0)" } ?? "-"
        let flavor = object["flavor"].map { "\($0)" } ?? "-"
        log("\(dashboard) 仪表型号=\(name) HUID=\(huid) channel=\(channel) flavor=\(flavor)，已回应本机 RSA 身份")
    }

    private func checkSerialNumber(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let sn = object["sn"].map { "\($0)" } ?? ""
        log("\(dashboard) SN 校验：\(text)")
        if variant == .standard { try reply(socket, request.command, payload: Data()) }
        let result: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn,
                                     "client_set": variant == .ns150la ? "" : "easy_conn"]
        try socket.write(TailingProtocol.control(Command.serialResult, payload: try TailingProtocol.json(result)))
        log("\(dashboard) → SN 校验通过")
    }

    private func reply(_ socket: TailingSocket, _ command: UInt32, payload: Data) throws {
        try socket.write(TailingProtocol.control(command &+ 1, payload: payload))
    }

    private static func timePayload(now: Date = Date(), timeZone: TimeZone = .current) throws -> Data {
        let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
        return try TailingProtocol.json([
            "time": milliseconds,
            "currentTime": milliseconds + Int64(timeZone.secondsFromGMT(for: now)) * 1_000,
            "currentTimeZone": timeZone.identifier,
            "dateTime": formatter.string(from: now)
        ])
    }

    // MARK: - 媒体面

    private func media(_ socket: TailingSocket, port: UInt16, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            log("\(dashboard) 媒体配置 command=16，长度=\(body.count)，原始字节=\(body.prefix(64).map { String(format: "%02x", $0) }.joined())")
            let capture = try Self.captureConfiguration(body, variant: variant)
            let size = capture.size
            let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
            let fps = size.fps, encoder = capture.encoder
            let alignedWidth = size.width, alignedHeight = size.height
            condition.lock()
            let changed = configured && (negotiated.width != size.width || negotiated.height != size.height)
            condition.unlock()
            guard !changed else { throw TailingError.protocolFailure("仪表会话内媒体尺寸发生变化，请重新连接") }
            try socket.write(TailingProtocol.auxiliary(Command.configCapture + 1, token: request.token, payload: capture.replyPayload))
            condition.lock()
            negotiated = MediaSize(width: alignedWidth, height: alignedHeight, fps: fps > 0 ? fps : 30)
            configured = true
            condition.broadcast()
            condition.unlock()
            log("\(dashboard) 仪表要求 \(width)×\(height)，原始帧率=\(capture.reportedFPS.map(String.init) ?? "缺省")，帧率参考=\(fps)，回应编码字段=\(encoder) → 回 17（\(alignedWidth)×\(alignedHeight)）")
        case Command.getVersion:
            var payload = Data()
            payload.appendLE(UInt32(3))
            payload.appendLE(UInt32(1))
            try socket.write(TailingProtocol.auxiliary(Command.getVersion + 1, token: request.token, payload: payload))
        case Command.mediaHeartbeat:
            try socket.write(TailingProtocol.auxiliary(Command.mediaHeartbeat + 1, token: request.token, payload: Data()))
        case Command.configExtend:
            let payload = try TailingProtocol.json(["state": 0])
            try socket.write(TailingProtocol.auxiliary(Command.configExtend + 1, token: request.token, payload: payload))
            log("\(dashboard) 扩展采集配置 \(request.payload.count) 字节 → 回 97")
        case Command.dataStart:
            condition.lock()
            guard configured else { condition.unlock(); throw TailingError.protocolFailure("仪表在媒体配置前请求开流") }
            mediaStarted = true; condition.broadcast(); condition.unlock()
            try socket.write(TailingProtocol.auxiliary(Command.dataStart + 1, token: request.token, payload: Data()))
            log("\(dashboard) 仪表要求开流，已回 113（等待仪表逐帧拉画面）")
        case Command.dataNext:
            condition.lock()
            // NS150LA expects a length reply for every pull, including empty frames.
            pendingFrameRequests = variant == .ns150la ? pendingFrameRequests + 1 : 1
            condition.broadcast()
            condition.unlock()
        default:
            log(String(format: "\(dashboard) 媒体通道 TCP%d 未命名命令 %d（%d 字节）",
                       Int(port), Int(request.command), request.payload.count))
        }
    }

    // MARK: - 逐帧发送

    func waitForH264Request() throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while !closed && failure == nil && pendingFrameRequests == 0 {
            if !condition.wait(until: deadline) { throw TailingError.timeout("等待仪表逐帧拉取画面") }
        }
        try checkLocked()
        pendingFrameRequests -= 1
    }

    func sendH264(_ accessUnit: Data) throws {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
        }
        var packet = Data()
        packet.appendLE(UInt32(accessUnit.count))
        packet.append(accessUnit)
        try writeVideo(packet)
        condition.lock()
        let count = framesSent + 1
        framesSent = count
        condition.unlock()
        if count <= 5 || count % 60 == 0 {
            log("\(dashboard) 第 \(count) 帧 \(accessUnit.count) 字节 已送")
        }
    }

    func sendEmptyFrame() throws {
        try writeVideo(Data(repeating: 0, count: 4))
    }

    private func writeVideo(_ packet: Data) throws {
        condition.lock()
        guard let socket = video, !closed else { condition.unlock(); throw TailingError.closed }
        condition.unlock()
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel("发送 H.264", error))
        }
    }

    private var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    /// 主控通道（10922）是否仍在服务。NS150LA 重连时用它决定能否跳过 10930 唤醒探测。
    var hasLiveSession: Bool {
        condition.lock(); defer { condition.unlock() }
        return !closed && connectedPorts.contains(Port.control)
    }

    /// 是否已有任意一条回连通道在服务（10922/10921/10920）。
    var hasAnyLiveChannel: Bool {
        condition.lock(); defer { condition.unlock() }
        return !closed && !connectedPorts.isEmpty
    }

    /// 把失败归类成「唤醒探测失败」或「会话内部异常」，避免真实原因被 10930 探测错误覆盖。
    func failureDescription(_ error: Error) -> String {
        condition.lock()
        let probeFailure = wakeProbeFailure
        let anyChannel = !closed && !connectedPorts.isEmpty
        condition.unlock()
        if !anyChannel, probeFailure != nil {
            return "唤醒探测失败（\(error.localizedDescription)）"
        }
        return "会话内部异常（\(error.localizedDescription)）"
    }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }

    func close() {
        condition.lock()
        if closed { condition.unlock(); return }
        closed = true
        let sockets = resources
        resources.removeAll()
        condition.broadcast()
        condition.unlock()
        sockets.forEach { $0.close() }
    }
}
