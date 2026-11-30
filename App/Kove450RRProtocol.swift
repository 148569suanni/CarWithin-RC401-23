import Foundation

/// Dialect captured from the 450RR Isle of Man II original cluster (reported firmware 8.17).
/// This is NOT a codec auto-detection extension to the legacy Erya JPEG protocol.
enum Kove450RRProtocol {
    static let width = 640, height = 352, fps = 30
    // Local encoder policy, not a conversion of the unresolved OK tail field.
    static let encoderBitrate = 2_000_000

    struct Parameters: Equatable {
        let portraitWidth: Int, portraitHeight: Int
        let landscapeWidth: Int, landscapeHeight: Int
        let fps: Int, rawTail: Int
        let wire: Data

        func validate() throws {
            // Deliberately accept only the captured capability fingerprint. 2000 is not
            // treated as an H.264 enum or as a proven kbps value.
            guard portraitWidth == 640, portraitHeight == 352,
                  landscapeWidth == 640, landscapeHeight == 352, fps == 30, rawTail == 2000 else {
                throw TailingError.protocolFailure("450RR 曼岛Ⅱ参数与已验证抓包不符，请导出诊断日志")
            }
        }
        var diagnostic: String {
            "OK hex=\(wire.map { String(format: "%02X", $0) }.joined(separator: " ")) portrait=\(portraitWidth)x\(portraitHeight) landscape=\(landscapeWidth)x\(landscapeHeight) fps=\(fps) rawTail=\(rawTail) (meaning unresolved)"
        }
    }
    enum Reply { case parameters(Parameters), event([String: Any]) }

    static func read(_ read: (Int) throws -> Data) throws -> Reply {
        func exact(_ count: Int) throws -> Data {
            let data = try read(count)
            guard data.count == count else { throw TailingError.protocolFailure("450RR 响应截断") }
            return data
        }
        let prefix = try exact(2)
        if prefix == Data([0x4f, 0x4b]) {
            let rest = try exact(11), b = [UInt8](rest)
            func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
            return .parameters(Parameters(portraitWidth: u16(0), portraitHeight: u16(2),
                landscapeWidth: u16(4), landscapeHeight: u16(6), fps: Int(b[8]), rawTail: u16(9), wire: prefix + rest))
        }
        // No ACK is required. Bounded parsing permits diagnostics if the peer sends one.
        guard prefix == Data([0xaa, 0xbb]) else { throw TailingError.protocolFailure("450RR 响应帧头不匹配") }
        let h = [UInt8](try exact(10))
        guard h[0] == 0xcc, h[1] == 0x0f else { throw TailingError.protocolFailure("450RR 响应功能不匹配") }
        let length = (0..<4).reduce(UInt32(0)) { $0 | UInt32(h[6 + $1]) << (8 * $1) }
        guard length > 0, length <= 4096 else { throw TailingError.protocolFailure("450RR 响应长度异常") }
        guard let json = try JSONSerialization.jsonObject(with: exact(Int(length))) as? [String: Any] else {
            throw TailingError.protocolFailure("450RR 响应 JSON 异常")
        }
        return .event(json)
    }

    // Official 0x04 advertises the source short/long edges; 0x06 follows orientation.
    // We advertise the fitted CarPlay canvas, not the capture phone's 1170x2532 screen.
    // Acceptance of these source dimensions remains a vehicle test item.
    static func start() -> Data { EryaProtocol.start(width: width, height: height) }
    static func periodic() -> Data {
        EryaProtocol.packet(6, payload: Data([0x80, 0x02, 0x60, 0x01]))
    }

    /// One Erya packet per NAL, all NALs of an access unit sharing the same timestamp.
    /// Captured bytes 4...7 are ZERO throughout; do not import MOTO-HUB's seq/checksum.
    static func video(_ annexB: Data, milliseconds: UInt32) throws -> (wire: Data, types: [UInt8]) {
        guard !annexB.isEmpty, annexB.count <= EryaProtocol.maximumPayload - 4 else {
            throw TailingError.protocolFailure("450RR H.264 长度异常")
        }
        let units = try AnnexB.units(in: annexB)
        guard units.count <= 256 else { throw TailingError.protocolFailure("450RR NAL 数量异常") }
        var wire = Data(), types: [UInt8] = []
        for unit in units {
            guard let first = unit.first, first & 0x80 == 0, (1...23).contains(first & 31) else {
                throw TailingError.protocolFailure("450RR H.264 NAL 异常")
            }
            var body = Data()
            EryaProtocol.appendLE(milliseconds, to: &body)
            body.append(contentsOf: [0, 0, 0, 1]); body.append(unit)
            wire.append(EryaProtocol.packet(0, payload: body))
            types.append(first & 31)
        }
        return (wire, types)
    }
}
