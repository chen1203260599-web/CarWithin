import Foundation

/// 春风 CFMOTO 仪表（MotoPlay / EasyConn / PXC）会话。
///
/// 拓扑和台铃/极核不同，是官方 APP 实车抓包确认的那一套：
/// 1. 手机是服务端，监听 10920（视频）/10921（媒体）/10922（控制）；
/// 2. 手机向 仪表:10930 发一次探测帧（0x70000010），仪表回 {"status":true} 后手机主动断开；
/// 3. 仪表反过来连回手机的三个端口，在 10922 上驱动控制握手（通道选择、身份、SN 校验）；
/// 4. 10921 上仪表下发采集配置与开流请求，10920 上仪表用 114 逐帧"拉"裸 H.264。
final class PxcConnection: @unchecked Sendable {
    struct MediaSize: Equatable {
        let width: Int
        let height: Int
        let fps: Int
    }

    /// 车机方言。`motoplay` = 春风/吉利这套原厂仪表；`niumao` = 牛猫车机（com.doubao.carhost 1.1.13，
    /// EC-UP-3765 / 1024×496@30）那一套：命令号在 0x3E0 / 0x3F0 / 0x600 / 0x450 / 0x410 / 0x610 区间，
    /// 视频不走 10920 主动推，而是塞在 10921 的 0x41 心跳应答和 10922 的 0x601 应答里。
    enum Dialect: String {
        case motoplay
        case niumao
        static var current: Dialect {
            Dialect(rawValue: UserDefaults.standard.string(forKey: "pandaDialect") ?? "") ?? .motoplay
        }
    }

    private enum Port {
        static let video: UInt16 = 10920
        static let media: UInt16 = 10921
        static let control: UInt16 = 10922
        static let probe: UInt16 = 10930
    }

    private enum Command {
        static let channelControl: UInt32 = 0x10000
        static let channelData: UInt32 = 0x20000
        static let clientInfo: UInt32 = 0x10010
        static let querySpeed: UInt32 = 0x10690
        static let checkSN: UInt32 = 0x103e0
        static let heartbeat: UInt32 = 0x70000000
        static let probe: UInt32 = 0x70000010
        static let probeAck: UInt32 = 0x70000011

        static let configCapture: UInt16 = 16
        static let getVersion: UInt16 = 48
        static let mediaHeartbeat: UInt16 = 64
        static let configExtend: UInt16 = 96
        static let dataStart: UInt16 = 112
        static let dataNext: UInt16 = 114
        /// 32：车机在推流中途下发的调整请求（码率/帧率一类），payload 为 18 字节的若干 LE 字段。
        static let midStreamAdjust: UInt16 = 32
    }

    private let localIP: String
    private var targetIP: String
    private var probePort: UInt16 = Port.probe
    private var discoveryPackage: String?
    private let discoversEasyConn: Bool
    private let phone: TailingPhoneInfo
    private let dashboard: String
    /// 本次会话使用的车机方言，由输出层显式传入（不再只读 UserDefaults，
    /// 这样牛猫车机和春风仪表可以同时存在于设置里而互不串味）。
    let dialect: Dialect
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void

    /// 车机在媒体通道上要求重发关键帧时回调（由输出层触发编码器强制 IDR）。
    var onKeyframeRequest: (() -> Void)?

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var closed = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var serial: String = ""
    private var video: TailingSocket?
    /// 各端口当前套接字，保活用（按端口索引）。
    private var channels: [UInt16: TailingSocket] = [:]
    private var keepaliveTimer: DispatchSourceTimer?
    private var keepaliveTicks = 0
    private var heartbeatReplies = 0
    private var mediaHeartbeats = 0
    private var configured = false
    private var mediaStarted = false
    private var frameRequested = false
    /// 10920 上仪表逐帧请求（114）携带的 token，送帧时要原样回填。
    private var pendingToken: UInt32 = 0
    private var negotiated = MediaSize(width: 800, height: 384, fps: 30)
    private var framesSent = 0
    private var pullMode = false
    private var requestsSeen = 0
    private var variantAdjusted = false
    private var lastAck32Payload: Data?
    private var lastAck32At: Date?
    private var ack32Retries = 0

    /// 送帧封装变体（0…3），存在 UserDefaults 里，跨连接轮换。
    static var frameVariant: Int {
        get { UserDefaults.standard.integer(forKey: "panda.frameVariant") }
        set { UserDefaults.standard.set(newValue, forKey: "panda.frameVariant") }
    }
    static var frameRotateEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "panda.frameRotate") }
        set { UserDefaults.standard.set(newValue, forKey: "panda.frameRotate") }
    }
    static var frameVariantLocked: Bool {
        get { UserDefaults.standard.bool(forKey: "panda.frameVariantLocked") }
        set { UserDefaults.standard.set(newValue, forKey: "panda.frameVariantLocked") }
    }
    private static let variantNames = ["A=8字节头/115", "B=8字节头/115/分片8000", "C=16字节头/0x10011", "D=8字节头/回显114/分片"]

    /// 车机在媒体通道下发 command=32（0x20）时，33（0x21）应答的载荷形态：
    /// 0=空应答，1=原样回显 18 字节，2=JSON {"state":0}。
    static var ack32Mode: Int {
        get { UserDefaults.standard.integer(forKey: "panda.ack32") }
        set { UserDefaults.standard.set(newValue, forKey: "panda.ack32") }
    }

    init(localIP: String, targetIP: String, phone: TailingPhoneInfo, dashboard: String,
         dialect: Dialect = .current,
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         discoversEasyConn: Bool = false,
         log: @escaping (String) -> Void) {
        self.dialect = dialect
        self.discoversEasyConn = discoversEasyConn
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
        let extensionFlag: UInt8
    }

    static func captureConfiguration(_ body: Data) throws -> CaptureConfiguration {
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
        return CaptureConfiguration(size: MediaSize(width: width & ~1, height: height % 2 == 0 ? height : height + 1, fps: fps),
            reportedFPS: reportedFPS, encoder: encoder == 0 ? 2 : encoder,
            extensionFlag: body.count >= 30 ? body[body.startIndex + 29] : 0)
    }

    /// 10930 的登记帧载荷。牛猫车机按 EasyConn 的 phone* 字段校验，少一个都当陌生端，
    /// 所以这里按参考实现的 l() 逐字段补齐（package 用 net.easyconn.carman.neutral）。
    static func probePayload(dialect: Dialect, phone: TailingPhoneInfo, package: String) throws -> Data {
        switch dialect {
        case .motoplay:
            return try TailingProtocol.json(["phoneType": "Android", "packageName": package])
        case .niumao:
            return try TailingProtocol.json([
                "phoneModel": phone.model,
                "phoneOs": "iOS",
                "phoneOsVersion": phone.systemVersion,
                "phoneType": "iOS",
                "phoneUUID": UUID().uuidString,
                "package": package,
                "phoneBrand": "Apple",
                "pxcVersion": "1.0.2",
                "token": "",
                "versionCode": phone.versionCode,
                "supportH264IFrame": true,
                // 以下字段取自 PDP 1.0.17（top.shareway.pdp）的手机侧实现 p/nl.java，
                // 牛猫/吉利是否逐个校验未知，默认按原厂字段集补齐，值留空避免伪造。
                "supportFunction": 0,
                "appVersionFingerPrint": "",
                "pubkey": "",
                "encryptedHUID": "",
                "bluetoothName": ""
            ])
        }
    }

    static func subnet(_ address: String) -> String {
        let parts = address.split(separator: ".")
        return parts.count == 4 ? parts.prefix(3).joined(separator: ".") : address
    }

    static func validatedMediaSize(_ body: Data) throws -> MediaSize {
        try captureConfiguration(body).size
    }

    func start() throws {
        // 手机热点网段会变（192.168.0.x / 192.168.1.x / 192.168.2.x）。若用户填的车机地址
        // 与本机不在同一网段，探测必然超时，这里直接丢弃该地址改用网关。
        if !targetIP.isEmpty, Self.subnet(targetIP) != Self.subnet(localIP) {
            log("\(dashboard) 用户地址 \(targetIP) 与本机 \(localIP) 不同网段，改用网关探测")
            targetIP = ""
        }
        if discoversEasyConn {
            if let endpoint = EasyConnDiscovery.find(expected: targetIP.isEmpty ? nil : targetIP) {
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

        try probe()

        // 部分 ARKE / 吉利车机只回连 10922（控制）与 10921（媒体），不开 10920（视频旧通道），
        // 因此这里不再强制要求 10920 连上，只等身份、媒体配置与开流请求。
        let deadline = Date().addingTimeInterval(40)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (huid == nil || !configured || !mediaStarted) {
            if !condition.wait(until: deadline) {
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
                let body = try Self.probePayload(dialect: dialect, phone: phone, package: discoveryPackage ?? phone.package)
                try socket.write(TailingProtocol.control(Command.probe, payload: body))
                let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 4) }
                let text = String(data: reply.payload, encoding: .utf8) ?? ""
                log("\(dashboard) 探测#\(attempt) ← 0x\(String(format: "%08x", reply.command)) \(text)")
                let object = (try? TailingProtocol.object(reply.payload)) ?? [:]
                let accepted = (object["status"] as? Bool == true) || (object["isOk"] as? Bool == true) || object.isEmpty
                guard reply.command == Command.probeAck, accepted else {
                    throw TailingError.protocolFailure("仪表拒绝了投屏探测：\(text)")
                }
                log("\(dashboard) 仪表同意投屏，正在等它回连 \(Port.control)/\(Port.media)/\(Port.video)")
                startKeepalive()
                return
            } catch {
                lastError = error
                log("\(dashboard) 探测仪表\(targetIP):\(Port.probe) 第 \(attempt) 次失败：\(error.localizedDescription)")
                if let tailing = error as? TailingError, case .system(_, let code) = tailing, code == EPERM {
                    log("系统拒绝访问局域网（EPERM）。请到 iPhone「设置 → 隐私与安全性 → 本地网络」把 CarWithin 打开后重试。")
                }
                if attempt < 4 { Thread.sleep(forTimeInterval: 1.2) }
            }
        }
        throw lastError ?? TailingError.timeout("探测仪表")
    }

    // MARK: - 保活

    /// 三层保活，各按 1 秒节拍发一轮，日志里能看到哪一层在被车机接受：
    /// ① 控制口 0x70000000（EasyConn 的会话心跳，应答应为 0x70000001）
    /// ② 媒体口命令 64 空载荷（应答 65）
    /// ③ 视频口命令 115、载荷长度 0 的空帧（和送帧同一套 8 字节头）
    private func startKeepalive() {
        condition.lock()
        if keepaliveTimer != nil { condition.unlock(); return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in self?.keepaliveTick() }
        keepaliveTimer = timer
        condition.unlock()
        timer.resume()
    }

    private func keepaliveTick() {
        condition.lock()
        if closed { condition.unlock(); return }
        let control = channels[Port.control]
        let media = channels[Port.media]
        let videoSocket = channels[Port.video]
        keepaliveTicks += 1
        let tick = keepaliveTicks
        condition.unlock()

        var sent: [String] = []
        if let control {
            do {
                try control.write(TailingProtocol.control(Command.heartbeat, payload: Data()))
                sent.append("控制口 0x70000000")
            } catch { log("\(dashboard) 控制口保活写入失败：\(error.localizedDescription)") }
        }
        if let media {
            do {
                try media.write(TailingProtocol.auxiliary(Command.mediaHeartbeat, token: 0, payload: Data()))
                sent.append("媒体口 64")
            } catch { log("\(dashboard) 媒体口保活写入失败：\(error.localizedDescription)") }
        }
        if let videoSocket, framesSent == 0 {
            // 视频口只在还没开始送帧时补空帧，避免和真实帧抢带宽。
            do {
                var packet = Data()
                packet.appendLE(UInt16(Command.dataNext + 1))
                packet.appendLE(UInt16(0))
                packet.appendLE(UInt32(0))
                try videoSocket.write(packet)
                sent.append("视频口空帧 115")
            } catch { log("\(dashboard) 视频口保活写入失败：\(error.localizedDescription)") }
        }
        if tick <= 10 || tick % 30 == 0 {
            log("\(dashboard) 保活第 \(tick) 拍：\(sent.isEmpty ? "无可用通道" : sent.joined(separator: " / "))")
        }
    }

    // MARK: - 反向连接

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                log("\(dashboard) ★ 仪表回连 TCP\(port)（来自 \(targetIP)）")
                condition.lock()
                if channels[port] == nil && !closed { channels[port] = socket }
                condition.unlock()
                if port == Port.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else { socket.close() }
                    condition.unlock()
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { fail(error) }
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        do {
            if port == Port.control {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readControl(onHead: rawDumpHook(port)) { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try control(socket, request)
                }
            } else {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary(onHead: rawDumpHook(port)) { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try media(socket, port: port, request)
                }
            }
        } catch {
            if let tailing = error as? TailingError, case .closed = tailing { return }
            if !isClosed { log("\(dashboard) TCP\(port) 链路中断：\(error.localizedDescription)") }
            fail(error)
        }
    }

    /// 原始帧导出（defaults 键 `pandaRawDump`）：把每个进来的帧头和载荷前 48 字节原样打成 hex，
    /// 用来反推车机侧帧格式（类别字、长度语义、校验字），不必再靠猜。
    private func rawDumpHook(_ port: UInt16) -> (Data) -> Void {
        guard UserDefaults.standard.bool(forKey: "pandaRawDump") else { return { _ in } }
        return { [weak self] head in
            guard let self else { return }
            let hex = head.map { String(format: "%02x", $0) }.joined(separator: " ")
            self.log("\(self.dashboard) TCP\(port) 原始头 \(head.count) 字节：\(hex)")
        }
    }

    // MARK: - 控制面

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        if dialect == .niumao, try niumaoControl(socket, request) { return }
        switch request.command {
        case Command.channelControl:
            try reply(socket, request.command, payload: Data())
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
            heartbeatReplies += 1
            if heartbeatReplies <= 5 || heartbeatReplies % 30 == 0 {
                log("\(dashboard) 车机控制口心跳应答第 \(heartbeatReplies) 次（0x70000001）")
            }
            try reply(socket, request.command, payload: Data())
        case 0x104A0:
            try newMediaChannel(request)
        default:
            let hex = request.payload.prefix(200).map { String(format: "%02x", $0) }.joined()
            log(String(format: "\(dashboard) 控制通道未命名命令 0x%08x（%d 字节）",
                       request.command, request.payload.count) + " raw=" + hex)
            let text = String(data: request.payload, encoding: .utf8) ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                log("\(dashboard) 未命名命令 0x\(String(format: "%08x", request.command)) 文本=\(text.prefix(240))")
            }
            // 逆向原包确认：Panda 车机对控制帧一律"命令+1 空应答"，先统一回包再观察后续。
            try reply(socket, request.command, payload: Data())
            log("\(dashboard) 已对 0x\(String(format: "%08x", request.command)) 回空应答（0x\(String(format: "%08x", request.command &+ 1))）")
        }
    }

    /// 牛猫车机方言的控制面应答表（命令号只比低 16 位，sub 原样回显）。
    /// 依据：classes.dex 的 J.j(int cmd, int sub, byte[] body, int id) 分发函数。
    private func niumaoControl(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws -> Bool {
        switch request.command & 0xFFFF {
        case 0x3F0:                      // 启动镜像 → 0x3F1，并强制一个 IDR
            try reply(socket, request.command, payload: Data())
            onKeyframeRequest?()
            log("\(dashboard) 牛猫 0x3F0 启动镜像 → 0x3F1，已要求关键帧")
            return true
        case 0x600:                      // 媒体请求 → 0x601 ch=0x7F 贴一帧视频
            condition.lock()
            let frame = latestFrame
            let token = latestFrameToken
            condition.unlock()
            let command: UInt32 = 0x007F_0601
            try socket.write(TailingProtocol.control(command, identifier: token, payload: frame ?? Data()))
            log("\(dashboard) 牛猫 0x600 → 0x601 ch=0x7F，帧 \(frame?.count ?? 0)B")
            return true
        case 0x450:                      // 时间同步 → 0x451
            let now = Int(Date().timeIntervalSince1970 * 1000)
            let body = try TailingProtocol.json([
                "time": now, "currentTime": now, "currentTimeZone": TimeZone.current.identifier
            ])
            try reply(socket, request.command, payload: body)
            log("\(dashboard) 牛猫 0x450 → 0x451 时间同步")
            return true
        case 0x410:
            try reply(socket, request.command, payload: try TailingProtocol.json(["status": true]))
            return true
        case 0x610:
            try reply(socket, request.command, payload: Data())
            return true
        case 0x3E0:
            let text = String(data: request.payload, encoding: .utf8) ?? ""
            if let object = try? TailingProtocol.object(request.payload), let sn = object["sn"].map({ "\($0)" }) {
                condition.lock(); serial = sn; condition.unlock()
            }
            try reply(socket, request.command, payload: Data())
            log("\(dashboard) 牛猫 0x3E0 SN 校验：\(text.prefix(120))")
            return true
        case 0x60:
            try reply(socket, request.command, payload: Data())
            return true
        default:
            // PDP 1.0.17 的做法：未知命令不忽略、也不回 cmd+1，而是固定回 0x80000010 空帧，
            // 头 16 字节 [cmd][len=16][len^cmd][id=请求载荷前 4 字节]。牛猫车机按这个行为更像原厂。
            if Self.fallbackEmptyFrame {
                try fallbackReply(socket, request)
                return true
            }
            return false
        }
    }

    /// 未知控制命令的兜底应答：0x80000010 + 16 字节头，id 回填请求载荷前 4 字节。
    /// 默认开启；`pandaFallbackEmpty = false` 可退回旧的「命令+1 空应答」路径。
    static var fallbackEmptyFrame: Bool {
        get {
            if UserDefaults.standard.object(forKey: "pandaFallbackEmpty") == nil { return true }
            return UserDefaults.standard.bool(forKey: "pandaFallbackEmpty")
        }
        set { UserDefaults.standard.set(newValue, forKey: "pandaFallbackEmpty") }
    }

    private func fallbackReply(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let command: UInt32 = 0x8000_0010
        // id 字段原样回填请求载荷的前 4 字节（按小端读成 UInt32 再写回，字节序不变）。
        let identifier = request.payload.count >= 4 ? request.payload.uint32LE(0) : 0
        try socket.write(TailingProtocol.control(command, identifier: identifier, payload: Data()))
        log(String(format: "\(dashboard) 未知命令 0x%08x → 兜底 0x80000010 空帧", request.command))
    }

    /// 0x104A0：车机下发新的加密媒体通道（ctrlPort / dataPort / pwd）。
    /// pwd 是用本机公钥加密的会话口令；这里先解密并打印，再尝试连上去看车机先发什么。
    private func newMediaChannel(_ request: TailingProtocol.Control) throws {
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let ctrl = (object["ctrlPort"] as? NSNumber)?.intValue ?? -1
        let data = (object["dataPort"] as? NSNumber)?.intValue ?? -1
        let pwd = object["pwd"].map { "\($0)" } ?? ""
        log("\(dashboard) ★ 车机下发加密媒体通道 ctrl=\(ctrl) data=\(data) pwd长度=\(pwd.count)")
        if let cipher = Data(base64Encoded: pwd), let identity {
            if let plain = try? identity.decryptPKCS1(cipher) {
                log("\(dashboard) ★ pwd 解出 \(plain.count) 字节：\(plain.prefix(96).map { String(format: "%02x", $0) }.joined())")
            } else {
                log("\(dashboard) pwd 无法用 PKCS#1 v1.5 解出（密文 \(cipher.count) 字节）")
            }
        }
        for (label, port) in [("ctrl", ctrl), ("data", data)] where port > 0 && port < 65536 {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                do {
                    let channel = try self.tracked(TailingSocket.create())
                    try channel.connect(localIP: self.localIP, remoteIP: self.targetIP, port: UInt16(port), timeout: 4)
                    self.log("\(self.dashboard) ★ 加密通道 \(label):\(port) 已连接")
                    if let first = try? channel.readExactly(64, timeout: 4) {
                        self.log("\(self.dashboard) ★ 加密通道 \(label) 先发 \(first.count) 字节：\(first.map { String(format: "%02x", $0) }.joined())")
                    }
                } catch {
                    self.log("\(self.dashboard) ★ 加密通道 \(label):\(port) 连接失败：\(error.localizedDescription)")
                }
            }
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
        let replyObject: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": identity.phoneID,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOsVersion": phone.systemVersion,
            "phoneOs": "iOS",
            "package": phone.package,
            "versionCode": phone.versionCode,
            "token": 0,
            "pubkey": try identity.publicKey().base64EncodedString(),
            "encryptedHUID": signature.base64EncodedString(),
            "bluetoothName": "CarWithin",
            "supportH264IFrame": true,
            "supportFunction": 0,
            "appVersionFingerPrint": "carwithin"
        ]
        try reply(socket, request.command, payload: try TailingProtocol.json(replyObject))
        condition.lock()
        self.huid = huid
        condition.broadcast()
        condition.unlock()
        let channel = object["channel"].map { "\($0)" } ?? "-"
        let flavor = object["flavor"].map { "\($0)" } ?? "-"
        log("\(dashboard) 仪表型号=\(name) HUID=\(huid) channel=\(channel) flavor=\(flavor)，已回应本机 RSA 身份")
        // 反向开局只对 ARKE 那代车机验证过；EC-CT-8958 这类新机型在收到这组包后会立刻复位，
        // 因此改成默认关闭，需要时用 defaults 打开（pandaReverseOpen = true）。
        if UserDefaults.standard.bool(forKey: "pandaReverseOpen") {
            for command: UInt32 in [0x204C0, 0x20020, 0x20030, 0x20050, 0x205A0] {
                try socket.write(TailingProtocol.control(command, payload: Data()))
                log("\(dashboard) 已发反向开局 0x\(String(format: "%08x", command))（空载荷）")
            }
        } else {
            log("\(dashboard) 跳过反向开局（未验证机型），等待车机继续下发配置")
        }
    }

    private func checkSerialNumber(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let sn = object["sn"].map { "\($0)" } ?? ""
        log("\(dashboard) SN 校验：\(text)")
        try reply(socket, request.command, payload: Data())
        let result: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn, "client_set": "easy_conn"]
        try socket.write(TailingProtocol.control(0x201c0, payload: try TailingProtocol.json(result)))
        log("\(dashboard) → SN 校验通过")
    }

    private func reply(_ socket: TailingSocket, _ command: UInt32, payload: Data) throws {
        try socket.write(TailingProtocol.control(command &+ 1, payload: payload))
    }

    // MARK: - 媒体面

    private func media(_ socket: TailingSocket, port: UInt16, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            log("\(dashboard) 媒体配置 command=16，长度=\(body.count)，原始字节=\(body.prefix(64).map { String(format: "%02x", $0) }.joined())")
            let capture = try Self.captureConfiguration(body)
            let size = capture.size
            let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
            let fps = size.fps, encoder = capture.encoder
            let ext = capture.extensionFlag
            let alignedWidth = size.width, alignedHeight = size.height
            condition.lock()
            let changed = configured && (negotiated.width != size.width || negotiated.height != size.height)
            condition.unlock()
            guard !changed else { throw TailingError.protocolFailure("仪表会话内媒体尺寸发生变化，请重新连接") }
            var payload = Data()
            payload.appendLE(encoder)
            payload.appendLE(UInt16(alignedWidth))
            payload.appendLE(UInt16(alignedHeight))
            payload.append(ext)
            try socket.write(TailingProtocol.auxiliary(Command.configCapture + 1, token: request.token, payload: payload))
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
            mediaHeartbeats += 1
            var payload = Data()
            if dialect == .niumao {
                condition.lock()
                payload = latestFrame ?? Data()
                condition.unlock()
            }
            if mediaHeartbeats <= 5 || mediaHeartbeats % 30 == 0 {
                log("\(dashboard) 媒体口心跳第 \(mediaHeartbeats) 次（回 65，附带 \(payload.count)B）")
            }
            try socket.write(TailingProtocol.auxiliary(Command.mediaHeartbeat + 1, token: request.token, payload: payload))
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
            frameRequested = true
            pendingToken = request.token
            let first = !pullMode
            pullMode = true
            requestsSeen += 1
            condition.broadcast()
            let count = requestsSeen
            condition.unlock()
            if first {
                let used = Self.frameRotateEnabled ? min(max(Self.frameVariant, 0), 3) : 0
            log("\(dashboard) 仪表开始逐帧请求（命令 114），改为按需送帧，当前封装变体 \(Self.variantNames[used])")
            } else if count % 30 == 0 {
                log("\(dashboard) 仪表已请求 \(count) 帧")
            }
        case Command.midStreamAdjust:
            let hex = request.payload.map { String(format: "%02x", $0) }.joined()
            // 参考实现（憨憨随行 / PandaPlay+）里 0x20 不是「码率调整」，是触摸/交互事件：
            // 固定 18 字节、带 action 枚举与坐标，坐标要以采集尺寸为界校验
            // （字符串证据：Invalid cmd32 length / Unknown cmd32 action: / media_touch_rejected_action /
            //  Touch coordinates outside capture dimensions）。
            let touch = PandaEcp.Touch.parse(request.payload)
            condition.lock()
            let extent = PandaEcp.MediaExtent(width: negotiated.width, height: negotiated.height)
            condition.unlock()
            let bounds = touch.inside(extent) ? "坐标在采集范围内" : "坐标越界（采集 \(extent.width)×\(extent.height)）"
            // 车机若在两秒内用相同载荷重发 32，说明上一次应答没被接受，自动换下一种载荷形态。
            let now = Date()
            if lastAck32Payload == request.payload, let last = lastAck32At, now.timeIntervalSince(last) < 2.0 {
                ack32Retries = min(ack32Retries + 1, 2)
                log("\(dashboard) 车机重发命令 32，切换到应答模式 \(ack32Retries)")
            } else {
                ack32Retries = 0
            }
            lastAck32Payload = request.payload
            lastAck32At = now
            let mode = min(max(Self.ack32Mode, ack32Retries), 2)
            let ackPayload: Data
            switch mode {
            case 1: ackPayload = request.payload           // 原样回显 18 字节
            case 2: ackPayload = (try? TailingProtocol.json(["state": 0])) ?? Data()
            default: ackPayload = Data()                   // 空应答
            }
            log("\(dashboard) 触摸事件 command=32 \(touch.summary)，\(bounds)，raw=\(hex) → 回 33（模式 \(mode)，\(ackPayload.count) 字节）并要求关键帧")
            try socket.write(TailingProtocol.auxiliary(Command.midStreamAdjust + 1, token: request.token, payload: ackPayload))
            onKeyframeRequest?()
            condition.lock(); frameRequested = true; condition.broadcast(); condition.unlock()
        default:
            let hex = request.payload.prefix(32).map { String(format: "%02x", $0) }.joined()
            log(String(format: "\(dashboard) 媒体通道 TCP%d 未命名命令 %d（%d 字节） raw=%@",
                       Int(port), Int(request.command), request.payload.count, hex))
            // EasyConn 的通用约定是"命令 + 1"应答；车机在收到空应答前会一直重发，重发两次后就整条 TCP 复位。
            // 未识别命令先按约定回空应答，避免被当成无响应而断开。
            do {
                try socket.write(TailingProtocol.auxiliary(request.command + 1, token: request.token, payload: Data()))
                log(String(format: "\(dashboard) 已对媒体命令 %d 回空应答（%d）", Int(request.command), Int(request.command) + 1))
            } catch {
                log("\(dashboard) 媒体命令 \(request.command) 应答失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 逐帧发送

    /// 缓存 SPS/PPS：车机侧解码器在非首个 IDR 上如果拿不到参数集就会解不出来，
    /// 表现为"画面出一帧后黑屏，几秒后车机主动复位 TCP"。这里在每个 IDR 前补齐参数集。
    private var spsCache: Data?
    private var ppsCache: Data?
    private static func withParameterSets(_ accessUnit: Data, sps: inout Data?, pps: inout Data?) -> Data {
        guard let units = try? AnnexB.units(in: accessUnit), !units.isEmpty else { return accessUnit }
        var hasSPS = false, hasPPS = false, hasIDR = false
        for unit in units {
            guard let head = unit.first else { continue }
            switch head & 0x1F {
            case 7: sps = unit; hasSPS = true
            case 8: pps = unit; hasPPS = true
            case 5: hasIDR = true
            default: break
            }
        }
        guard hasIDR, !hasSPS || !hasPPS, let sps, let pps else { return accessUnit }
        var body = Data([0, 0, 0, 1]); body.append(sps)
        body.append(contentsOf: [0, 0, 0, 1]); body.append(pps)
        body.append(accessUnit)
        return body
    }

    static func nalSummary(_ data: Data) -> String {
        guard let units = try? AnnexB.units(in: data) else { return "?" }
        let types = units.compactMap { $0.first.map { String($0 & 0x1F) } }
        return types.joined(separator: "/")
    }

    /// 本连接是否已经送出过带 IDR(NAL 5) 的帧。
    private var idrSent = false
    /// 牛猫车机方言下，最近一帧编码结果先存这里，等车机来要（0x600 / 0x40）再贴着应答发出去。
    private var latestFrame: Data?
    private var latestFrameToken: UInt32 = 0
    var hasSentIDR: Bool { condition.lock(); defer { condition.unlock() }; return idrSent }

    /// ARKE / 吉利这代车机不回 114（拉帧请求），而是要求手机回 113 后直接按帧率推流；
    /// 所以这里不再阻塞等待，只清掉可能残留的请求标记，让外层按 fps 自由推送。
    /// 车机在拿到第一帧可解码画面之后就不再发 114 了（实测：送出一帧
    /// NAL 7/8/6/5 之后，10920 上再无请求，5 秒后被 54 复位）。
    /// 说明它首帧之后的节奏期望由手机掌握，所以这里改成"以 fps 为上限的推流"：
    /// 有请求立刻送，没有请求最多等一个帧间隔就送下一帧。
    func waitForH264Request(interval: Double = 1.0 / 30.0) throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        if frameRequested {
            frameRequested = false
            return
        }
        let deadline = Date().addingTimeInterval(interval)
        while !frameRequested {
            try checkLocked()
            if Date() >= deadline { break }
            condition.wait(until: min(deadline, Date().addingTimeInterval(0.01)))
        }
        try checkLocked()
        frameRequested = false
    }

    func sendH264(_ accessUnit: Data) throws {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
        }
        condition.lock()
        // 牛猫车机不解 10920 主动推流：视频是"贴着 10921 心跳 / 10922 的 0x601 应答"回上去的，
        // 所以 niumao 方言下没有 10920 套接字也算正常，只要求连接没关。
        guard !closed, dialect == .niumao || video != nil else { condition.unlock(); throw TailingError.closed }
        let socket = video
        condition.unlock()
        let body = Self.withParameterSets(accessUnit, sps: &spsCache, pps: &ppsCache)
        let nalSummary = Self.nalSummary(body)
        // 仪表在 114 上一帧都没多要就复位视频口，说明是"帧封装"层面的解析失败。
        // 车机侧到底要哪种封装，静态逆向还没拿到确证，这里做成"多封装轮转"：
        // 每次 YouTube 式尝试一种封装，只有在同一连接里被连续要够 20 帧才算成功并锁定。
        condition.lock()
        let token = pendingToken
        condition.unlock()
        let variant = Self.frameRotateEnabled ? min(max(Self.frameVariant, 0), 3) : 0
        let chunk = 8_000
        var packet = Data()
        switch variant {
        case 0:
            // 8 字节辅助头 + 命令 115（114 的应答），单包整帧
            guard body.count <= 0xFFFE else { throw TailingError.protocolFailure("单帧超过 65534 字节") }
            packet.appendLE(UInt16(Command.dataNext + 1))
            packet.appendLE(UInt16(body.count))
            packet.appendLE(token)
            packet.append(body)
        case 1:
            // 同上，但按 ≤8000 字节分片（参考包里有 maxFrameBytes / frameTooLarge）
            var offset = 0
            while offset < body.count {
                let end = min(offset + chunk, body.count)
                let slice = body[offset..<end]
                packet.appendLE(UInt16(Command.dataNext + 1))
                packet.appendLE(UInt16(slice.count))
                packet.appendLE(token)
                packet.append(contentsOf: slice)
                offset = end
            }
        case 2:
            // 16 字节控制头：u32 命令 0x00010011 / u32 总长(含头) / u32(命令^总长) / u32 帧序号
            guard body.count <= 8 * 1_024 * 1_024 else { throw TailingError.protocolFailure("单帧过长") }
            let cmd: UInt32 = 0x0001_0011
            let total = UInt32(16 + body.count)
            packet.appendLE(cmd)
            packet.appendLE(total)
            packet.appendLE(cmd ^ total)
            packet.appendLE(UInt32(framesSent))
            packet.append(body)
        default:
            // 8 字节辅助头，但命令回显 114 原命令，分片 ≤8000
            var offset = 0
            while offset < body.count {
                let end = min(offset + chunk, body.count)
                let slice = body[offset..<end]
                packet.appendLE(UInt16(Command.dataNext))
                packet.appendLE(UInt16(slice.count))
                packet.appendLE(token)
                packet.append(contentsOf: slice)
                offset = end
            }
        }
        if dialect == .niumao {
            // 牛猫车机不主动开 10920 收流：帧先存着，等它在 10921 的 0x40 心跳
            // 或 10922 的 0x600 来要，再贴着应答发出去（见 media()/niumaoControl）。
            condition.lock()
            latestFrame = body
            latestFrameToken = token
            condition.unlock()
            if nalSummary.contains("5") { idrSent = true }
            condition.lock()
            framesSent += 1
            condition.broadcast()
            condition.unlock()
            return
        }
        guard let socket else { throw TailingError.closed }
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel("发送 H.264", error))
        }
        if nalSummary.contains("5") { idrSent = true }
        condition.lock()
        let count = framesSent + 1
        framesSent = count
        condition.unlock()
        if count <= 20 || count % 60 == 0 {
            log("\(dashboard) 第 \(count) 帧 \(accessUnit.count) 字节 NAL=\(nalSummary) 已送")
        }
    }

    private var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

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
        let sent = framesSent
        let seen = requestsSeen
        condition.unlock()
        if !Self.frameRotateEnabled {
            // 不轮换：固定使用变体 A（唯一被车机连续接受过 120 帧的封装）
        } else if variantAdjusted {
            // 一次连接只允许换一次，失败回调会被三条通道各触发一次
        } else if sent > 0 && seen >= 20 && !Self.frameVariantLocked {
            Self.frameVariantLocked = true
            log("\(dashboard) 变体 \(Self.variantNames[min(Self.frameVariant, 3)]) 已稳定收帧 \(seen) 个请求，锁定该封装")
        } else if seen > 0 && seen < 20 && !Self.frameVariantLocked {
            variantAdjusted = true
            let next = (Self.frameVariant + 1) % Self.variantNames.count
            Self.frameVariant = next
            log("\(dashboard) 变体 \(Self.variantNames[min(Self.frameVariant, 3)]) 被拒（仅 \(seen) 个请求、送 \(sent) 帧），下次连接改用 \(Self.variantNames[next])")
        }
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }

    func close() {
        condition.lock()
        let timer = keepaliveTimer
        keepaliveTimer = nil
        if closed { condition.unlock(); return }
        closed = true
        let sockets = resources
        resources.removeAll()
        condition.broadcast()
        condition.unlock()
        timer?.cancel()
        sockets.forEach { $0.close() }
    }
}
