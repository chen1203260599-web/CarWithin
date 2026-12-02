//
//  PandaEcpReference.swift
//  从「憨憨随行 / PandaPlay+」(bundle com.hanhan.suixing，签名标识 top.shareway.pandaplayplus.ios)
//  的 arm64 二进制里整理出来的 ECP 协议骨架，用于在 CarWithin Panda 侧做对照实现。
//
//  取证方式：Swift 类型/字段元数据（__swift5_types / __swift5_fieldmd / __swift5_reflstr）、
//  错误枚举字符串、运行期日志串。凡是「字段布局」是从类型元数据确认的，标 confirmed；
//  凡是只有字符串证据、需要实机对照的，标 hypothesis。
//

import Foundation

enum PandaEcp {

    // MARK: - 限制（对应 EcpCodec / EcpLimits 的报错项）

    /// 参考实现里 EcpCodec 的报错枚举（字符串取证，confirm）：
    /// invalidMagic / invalidLength / headerChecksum / payloadChecksum / frameLimit /
    /// frameTooLarge / truncatedFrame / frameCountLimit / invalidString / invalidField
    struct Limits {
        var maxFrameBytes: Int = 65534     // 参考实现 maxFrameBytes（hypothesis：与 8 字节头 u16 长度上限一致）
        var maxFramesPerPush: Int = 64     // 参考实现 maxFramesPerPush（hypothesis）
        var earlyFrames: Int = 2           // 参考实现 maxEarlyFrames

        static let `default` = Limits()
    }

    enum CodecError: Error, CustomStringConvertible {
        case invalidLimits, invalidMagic, invalidLength, headerChecksum, payloadChecksum
        case frameLimit, frameTooLarge, truncatedFrame, frameCountLimit
        case invalidString, invalidField

        var description: String {
            switch self {
            case .invalidLimits: return "invalidLimits"
            case .invalidMagic: return "invalidMagic"
            case .invalidLength: return "invalidLength"
            case .headerChecksum: return "headerChecksum"
            case .payloadChecksum: return "payloadChecksum"
            case .frameLimit: return "frameLimit"
            case .frameTooLarge: return "frameTooLarge"
            case .truncatedFrame: return "truncatedFrame"
            case .frameCountLimit: return "frameCountLimit"
            case .invalidString: return "invalidString"
            case .invalidField: return "invalidField"
            }
        }
    }

    // MARK: - 帧

    /// 参考实现的 EcpFrame：init(headerExt: Int, payload: Data) —— 两个字段，元数据确认。
    /// 语义 hypothesis：headerExt 是「8 字节辅助头被合并进 Int」的那个头（命令 + 长度 + token），
    /// payload 是命令体（Annex B 帧时为裸 H.264 访问单元）。
    struct Frame {
        var headerExt: Int
        var payload: Data

        /// 从 headerExt 里拆出命令、长度、token（与 TailingProtocol.auxiliary 的 8 字节布局一致）。
        /// 取值规则：低 16 位＝命令，次低 16 位＝长度，高 32 位＝token（小端序拼出来）。
        var command: UInt16 { UInt16(truncatingIfNeeded: headerExt) }
        var length: UInt16 { UInt16(truncatingIfNeeded: headerExt >> 16) }
        var token: UInt32 { UInt32(truncatingIfNeeded: headerExt >> 32) }
    }

    // MARK: - 编码

    /// 参考实现：EcpCodec.encode(_:limits:) -> [UInt8]、decode(_:limits:) -> EcpFrame、
    /// checksum(_:) -> UInt8、headerXOR 计算属性（字符串取证，confirm）。
    ///
    /// 校验方式 hypothesis（与车机实测的 8 字节辅助头对齐）：
    ///   u16 命令 / u16 长度 / u32 token，长度不含头；
    ///   headerXOR = 命令 ^ 长度（参考实现里 EcpFrame 的这个属性名就是 headerXOR）。
    enum Codec {

        static func headerXOR(command: UInt16, length: UInt16) -> UInt16 {
            command ^ length
        }

        /// 参考实现的 checksum(_:) 是对 [UInt8] 求校验和，返回值只有 1 字节（UInt8）。
        /// hypothesis：逐字节累加后取低 8 位（最常见的一种；与 payloadChecksum 报错项对应）。
        static func checksum(_ bytes: [UInt8]) -> UInt8 {
            var sum: UInt16 = 0
            for byte in bytes { sum = (sum &+ UInt16(byte)) & 0xFFFF }
            return UInt8(truncatingIfNeeded: sum & 0xFF)
        }

        static func encode(_ frame: Frame, limits: Limits = .default) throws -> [UInt8] {
            guard frame.payload.count <= limits.maxFrameBytes else { throw CodecError.frameTooLarge }
            let command: UInt16 = frame.command
            let length = UInt16(frame.payload.count)
            var out = [UInt8]()
            out.reserveCapacity(8 + frame.payload.count)
            out.append(contentsOf: withUnsafeBytes(of: command.littleEndian) { Array($0) })
            out.append(contentsOf: withUnsafeBytes(of: length.littleEndian) { Array($0) })
            out.append(contentsOf: withUnsafeBytes(of: frame.token.littleEndian) { Array($0) })
            out.append(contentsOf: frame.payload)
            return out
        }

        static func decode(_ bytes: [UInt8], limits: Limits = .default) throws -> Frame {
            guard !bytes.isEmpty else { throw CodecError.truncatedFrame }
            guard bytes.count <= limits.maxFrameBytes + 8 else { throw CodecError.frameTooLarge }
            guard bytes.count >= 8 else { throw CodecError.truncatedFrame }
            let command = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
            let length = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
            let token = UInt32(bytes[4]) | (UInt32(bytes[5]) << 8) | (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 24)
            guard Int(length) + 8 <= bytes.count else { throw CodecError.invalidLength }
            let headerExt = (Int(token) << 32) | (Int(length) << 16) | Int(command)
            return Frame(headerExt: headerExt, payload: Data(bytes[8..<(8 + Int(length))]))
        }
    }

    // MARK: - 采集配置（对应 CaptureConfig）

    /// 参考实现 CaptureConfig 的报错项（字符串取证，confirm）：
    /// shortCaptureBody / invalid capture configuration / truncated capture configuration /
    /// Invalid capture dimensions / Unsupported capture orientation /
    /// Capture is not configured with a supported orientation /
    /// Capture dimensions conflict with orientation / captureFPSUnsupported /
    /// captureReconfigurationUnsupported / Capture is not configured
    ///
    /// 字段布局 hypothesis（与车机下发的 16 字节媒体配置一致）：
    ///   u16 width / u16 height / u32 fps / u32 encoder / 尾随扩展字节（第 30 字节起为 orientation 一类）
    struct Capture {
        var width: Int
        var height: Int
        var reportedFPS: Int
        var encoder: Int
        var extensionFlag: UInt8
        var orientation: UInt8

        var fps: Int { (1...60).contains(reportedFPS) ? reportedFPS : 30 }

        static func parse(_ body: Data) throws -> Capture {
            guard body.count >= 4 else { throw CodecError.truncatedFrame }        // shortCaptureBody
            let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
            guard (240...1920).contains(width), (240...1080).contains(height) else {
                throw CodecError.invalidField                                       // Invalid capture dimensions
            }
            let fps = body.count >= 8 ? Int(body.uint32LE(4)) : 0
            let encoder = body.count >= 12 ? Int(body.uint32LE(8)) : 2
            let ext = body.count >= 30 ? body[body.startIndex + 29] : 0
            let orientation = body.count >= 31 ? body[body.startIndex + 30] : 0
            guard (0...60).contains(fps) else { throw CodecError.invalidField }    // captureFPSUnsupported
            guard orientation & 0xFC == 0 else { throw CodecError.invalidField }   // Unsupported capture orientation
            return Capture(width: width & ~1, height: height % 2 == 0 ? height : height + 1,
                           reportedFPS: fps, encoder: encoder == 0 ? 2 : encoder,
                           extensionFlag: ext, orientation: orientation)
        }
    }

    // MARK: - 命令 32（0x20）＝触摸事件

    /// 参考实现证据（字符串）：`Invalid cmd32 length`、`Unknown cmd32 action: `、
    /// `media_touch_rejected_action`、`Touch coordinates outside capture dimensions`、
    /// 字段 `touchAction` / `touchPhase` / `touchWake` / `NativeMediaTouchGeometry`。
    ///
    /// 结论：0x20 不是「码率调整」，是**触摸/交互事件**，固定长度（18 字节），
    /// 带 action 枚举与坐标，坐标必须以采集尺寸为界做越界校验。
    /// 字段布局 hypothesis（18 字节 = u32 action + u32 x + u32 y + u32 reserved + u16 flags）：
    ///   只做日志与越界判断，不猜测语义。
    struct Touch {
        var rawAction: UInt32
        var rawX: UInt32
        var rawY: UInt32
        var rawExtra: UInt32
        var flags: UInt16
        var payloadLength: Int

        /// 常见取法：前四个 u32 依次是 action / x / y / reserved。
        static func parse(_ payload: Data) -> Touch {
            let a = payload.count >= 4 ? payload.uint32LE(0) : 0
            let x = payload.count >= 8 ? payload.uint32LE(4) : 0
            let y = payload.count >= 12 ? payload.uint32LE(8) : 0
            let e = payload.count >= 16 ? payload.uint32LE(12) : 0
            let f = payload.count >= 18 ? payload.uint16LE(16) : 0
            return Touch(rawAction: a, rawX: x, rawY: y, rawExtra: e, flags: f, payloadLength: payload.count)
        }

        func inside(_ size: MediaExtent) -> Bool {
            Int(rawX) < size.width + 1 && Int(rawY) < size.height + 1
        }

        var summary: String {
            "action=\(rawAction) x=\(rawX) y=\(rawY) extra=\(rawExtra) flags=\(flags) len=\(payloadLength)"
        }
    }

    struct MediaExtent {
        var width: Int
        var height: Int
    }

    // MARK: - 会话节奏（对应参考实现里的 demand / ack / keyframe 账本）

    /// 参考实现字段（元数据确认）：hasVideoDemand、onVideoDemand、deferredPulls、maxEarlyFrames、
    /// preparedIFrame、heartbeatFrame、captureAckPending、lastDemandAt、maximumDemandGap、
    /// demandCount、keyframeRequests、keyframeTimeouts、skippedFrames。
    struct SessionPolicy {
        var hasVideoDemand = false
        var captureAckPending = false
        var preparedIFrame = false
        var heartbeatFrame: Data?
        var lastDemandAt: Date?
        var maximumDemandGap: TimeInterval = 0
        var demandCount = 0
        var keyframeRequests = 0
        var keyframeTimeouts = 0

        mutating func noteDemand(now: Date = Date()) {
            if let last = lastDemandAt {
                maximumDemandGap = max(maximumDemandGap, now.timeIntervalSince(last))
            }
            lastDemandAt = now
            demandCount += 1
            hasVideoDemand = true
        }

        mutating func clearDemand() { hasVideoDemand = false }

        mutating func requestKeyframe() { keyframeRequests += 1 }

        var ledger: String {
            "demand=\(demandCount) gap=\(String(format: "%.2f", maximumDemandGap))s "
            + "keyframe=\(keyframeRequests)/\(keyframeTimeouts) ackPending=\(captureAckPending ? 1 : 0)"
        }
    }
}

private extension Data {
    func uint16LE(_ offset: Int) -> UInt16 {
        guard count >= offset + 2 else { return 0 }
        let start = index(startIndex, offsetBy: offset)
        return UInt16(self[start]) | (UInt16(self[start + 1]) << 8)
    }

    func uint32LE(_ offset: Int) -> UInt32 {
        guard count >= offset + 4 else { return 0 }
        let start = index(startIndex, offsetBy: offset)
        return UInt32(self[start]) | (UInt32(self[start + 1]) << 8)
            | (UInt32(self[start + 2]) << 16) | (UInt32(self[start + 3]) << 24)
    }
}
