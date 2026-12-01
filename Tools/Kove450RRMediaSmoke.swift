import Foundation
import CoreImage
import VideoToolbox

private struct Failure: Error { let message: String }
private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(message: message) }
}
private final class Box<T>: @unchecked Sendable {
    let lock = NSLock(); var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func update(_ fn: (inout T) -> Void) { lock.withLock { fn(&value) } }
    func set(_ value: T) { lock.lock(); self.value = value; lock.unlock() }
}
enum PxcConnection { enum Variant { case standard, ns150la, ns125la } }
struct CfmotoProfile {
    let width: Int; let height: Int; let fps: Int; let bitrate: Int; let label: String
    var discoversEasyConn = false
    var pxcVariant: PxcConnection.Variant = .standard
}
struct ConfigurationError: Error { let message: String; init(_ message: String) { self.message = message } }
final class ThinkerRideBLE {
    func connect(id: UUID, byteCat: Bool, ready: @escaping () -> Void, failure: @escaping (String) -> Void) { fatalError("Wrong transport") }
    func stop() {}
}

private struct Observation {
    let time: UInt32
    let phase: Int
    let inset: Int
    let key: Bool
}

private final class SyntheticSource {
    private let result: Box<Result<H264EncodedFrame, Error>?>
    private let encoder: H264Encoder
    private let images: [CVPixelBuffer]
    private var index: Int64 = 0
    init(width: Int, height: Int) throws {
        let result = Box<Result<H264EncodedFrame, Error>?>(nil)
        self.result = result
        encoder = try H264Encoder(width: width, height: height, fps: 30, bitrate: 2_000_000) { result.set($0) }
        images = try (0..<4).map { try Self.image(width, height, phase: $0) }
    }
    deinit { encoder.invalidate() }
    func frame(phase: Int, key: Bool = false) throws -> H264EncodedFrame {
        result.set(nil)
        try encoder.encode(images[phase], presentationTime: CMTime(value: index, timescale: 30), forceKeyframe: key)
        index += 1
        encoder.complete()
        guard let frame = try result.get()?.get() else { throw Failure(message: "missing synthetic input frame") }
        return frame
    }
    // Red, green, blue, yellow; top/bottom AND left/right are distinguishable.
    private static func image(_ width: Int, _ height: Int, phase: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &buffer) == 0,
              let buffer else { throw Failure(message: "pixel buffer allocation") }
        let palette: [UInt32] = [0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffff00]
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt32.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
        for y in 0..<height {
            let row = base.advanced(by: y * stride), quadrant = y < height / 2 ? 0 : 2
            row.initialize(repeating: palette[(quadrant + phase) % 4], count: width / 2)
            row.advanced(by: width / 2).initialize(repeating: palette[(quadrant + phase + 1) % 4], count: width - width / 2)
        }
        return buffer
    }
}

/// Independent receiver: collect every NAL with the same timestamp into one AU
/// (including multi-slice pictures), then decode that AU exactly once.
private final class VideoPeer {
    let observations = Box<[Observation]>([])
    let failure = Box<Error?>(nil)
    let done = DispatchSemaphore(value: 0)
    let stopping = Box(false)
    private var decoder: TailingH264Decoder?
    private var sets = VideoParameterSets(codec: .h264)
    private let image = Box<CVPixelBuffer?>(nil), decodeError = Box<Error?>(nil)
    private var stamp: UInt32?
    private var units: [Data] = []

    func receive(control: TailingSocket, video: TailingSocket) {
        defer { decoder?.invalidate(); done.signal() }
        do {
            let cp = try control.accept(remoteIP: "127.0.0.1"), vp = try video.accept(remoteIP: "127.0.0.1")
            defer { cp.close(); vp.close() }
            try expect(vp.readExactly(16) == Kove450RRProtocol.start(), "start packet")
            try vp.write(Data([0x4f,0x4b,0x80,2,0x60,1,0x80,2,0x60,1,30,0xd0,7]))
            while true {
                let header: Data
                do { header = try vp.readExactly(12, timeout: 6) }
                catch TailingError.closed where stopping.get() { try finishAU(); return }
                let length = Int(header.uint32LE(8))
                try expect(header.prefix(3) == Data([0xaa,0xbb,0xcc]) && header[4..<8].allSatisfy { $0 == 0 }
                           && length <= EryaProtocol.maximumPayload, "wire envelope")
                let body = try vp.readExactly(length)
                if header[3] == 6 {
                    try expect(body == Data([0x80,2,0x60,1]), "periodic dimensions")
                    continue
                }
                try expect(header[3] == 0 && body.count > 8 && body[4..<8] == Data([0,0,0,1]), "H.264 envelope")
                let parsed = try AnnexB.units(in: Data(body.dropFirst(4)))
                try expect(parsed.count == 1, "one NAL per packet")
                let time = body.uint32LE(0)
                if let previous = stamp, previous != time {
                    try expect(time &- previous < 10_000, "forward millisecond time")
                    try finishAU()
                }
                stamp = time
                units.append(parsed[0])
            }
        } catch { failure.set(error) }
    }
    private func finishAU() throws {
        guard let stamp, !units.isEmpty else { return }
        defer { units.removeAll(keepingCapacity: true) }
        let types = units.map { $0[0] & 31 }
        let key = types.contains(5)
        try expect(key || types.contains(1), "timestamp group has no picture")
        if key {
            guard let s = types.firstIndex(of: 7), let p = types.firstIndex(of: 8), let i = types.firstIndex(of: 5),
                  s < i, p < i, units[s].count >= 4 else { throw Failure(message: "IDR lacks SPS/PPS with its timestamp") }
            try expect(units[s][1] == 77 && units[s][3] == 30, "actual Main Level 3.0")
        }
        for unit in units { sets.absorb(unit) }
        if decoder == nil {
            try expect(key && sets.isComplete, "first picture is independently decodable")
            decoder = try TailingH264Decoder(configuration: sets.decoderConfigurationRecord(),
                output: { [image] in image.set($0) }, failure: { [decodeError] in decodeError.set($0) })
        }
        let picture = units.filter { VideoCodec.h264.parameterSet($0) == nil }
        image.set(nil); decodeError.set(nil)
        try decoder!.decode(AnnexB.lengthPrefixed(picture), presentationTimeMicroseconds: Int64(stamp) * 1000, isKeyframe: key)
        decoder!.waitForFrames()
        if let error = decodeError.get() { throw error }
        guard let image = image.get() else { throw Failure(message: "current AU produced no image") }
        let (phase, inset) = try Self.geometry(of: image)
        observations.update { $0.append(.init(time: stamp, phase: phase, inset: inset, key: key)) }
    }
    private static func geometry(of buffer: CVPixelBuffer) throws -> (Int, Int) {
        try expect(CVPixelBufferGetWidth(buffer) == 640 && CVPixelBufferGetHeight(buffer) == 352
                   && CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA, "decoded dimensions/format")
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        func color(_ x: Int, _ y: Int) -> Int {
            let p = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer) + 4 * x)
            let rgb = [p[2], p[1], p[0]]
            if rgb.allSatisfy({ $0 < 32 }) { return -1 }
            for (i, mask) in [[1,0,0],[0,1,0],[0,0,1],[1,1,0]].enumerated() {
                if zip(rgb, mask).allSatisfy({ $1 == 1 ? $0 > 190 : $0 < 65 }) { return i }
            }
            return -2
        }
        let quadrants = [(120,88),(520,88),(120,264),(520,264)].map(color)
        let phase = quadrants[0]
        try expect(phase >= 0 && quadrants == (0..<4).map { (phase + $0) % 4 }, "color and orientation: \(quadrants)")
        try expect(color(2,176) == -1 && color(637,176) == -1, "centered aspect-fit black edges")
        guard let left = (2..<120).first(where: { color($0,176) >= 0 }),
              let right = (2..<120).first(where: { color(639-$0,176) >= 0 }) else { throw Failure(message: "missing fit edges") }
        try expect(abs(left-right) <= 3, "symmetric letterbox")
        return (phase, left)
    }
    func wait(_ label: String, timeout: Double = 5, until predicate: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !predicate() {
            if let error = failure.get() { throw error }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure(message: label) }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
}

@main struct Kove450RRMediaSmoke {
    static func main() {
        DispatchQueue.global().async {
            do { try run(); exit(0) }
            catch { FileHandle.standardError.write(Data("FAIL media: \(error)\n".utf8)); exit(1) }
        }
        dispatchMain()
    }
    static func run() throws {
        let c = try TailingSocket.listening(localIP: "127.0.0.1", port: 0), v = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        let output = MotorcycleOutput(name: "kove-media-test"), peer = VideoPeer()
        defer { output.stop(); c.close(); v.close() }
        let requests = Box(0), state = Box("")
        DispatchQueue.global().async { peer.receive(control: c, video: v) }
        output.start(localAddress: "127.0.0.1", targetAddress: "127.0.0.1", device: nil, profile: .kove450RRManIsland2,
            eryaVideoPort: try v.localPort, eryaControlPort: try c.localPort, onState: { state.set($0) },
            onLog: { _ in }, requestKeyframe: { requests.update { $0 += 1 } })
        func append(_ frame: H264EncodedFrame) { output.append(frame.data, codec: .h264, keyframe: frame.isKeyframe) }
        let source = try SyntheticSource(width: 960, height: 544)
        for phase in 0..<4 {
            for i in 0..<6 {
                append(try source.frame(phase: phase, key: phase == 0 && i == 0))
                Thread.sleep(forTimeInterval: 0.033)
            }
            try peer.wait("changing input phase \(phase)") { peer.observations.get().last?.phase == phase }
        }
        let prior = peer.observations.get().count
        try peer.wait("quiet, live source continues to show static page") {
            let frames = peer.observations.get()
            return frames.count >= max(40, prior + 12) && frames.filter(\.key).count >= 2
        }
        let staticRun = peer.observations.get()
        try expect(staticRun.dropFirst(prior).allSatisfy { $0.phase == 3 }, "static frame content")
        try expect(staticRun.allSatisfy { abs($0.inset - 9) <= 3 }, "960×544 aspect-fit width")
        let measured = Double(staticRun.count - 1) * 1000 / Double(staticRun.last!.time &- staticRun.first!.time)

        func assertPaused(_ label: String) throws {
            // Allow one AU already in the compositor/TCP pipeline to drain.
            Thread.sleep(forTimeInterval: 0.15)
            let count = peer.observations.get().count
            Thread.sleep(forTimeInterval: 0.30)
            try expect(peer.observations.get().count == count, label)
        }
        output.append(Data([0x44,0x22]), codec: .h264, keyframe: false)
        try peer.wait("decode failure requests IDR") { requests.get() > 0 && state.get() == CWL("仪表已连接，等待有效 CarPlay 关键帧…") }
        try assertPaused("decode failure stops cached frames")
        Thread.sleep(forTimeInterval: 0.15) // allow decoder's existing 0.5 s retry backoff
        append(try source.frame(phase: 1, key: true))
        try peer.wait("recovery IDR after decode failure") { peer.observations.get().contains { $0.phase == 1 && $0.key && $0.time &- staticRun.last!.time < 10_000 } }

        let replacement = try SyntheticSource(width: 800, height: 600)
        let next = try replacement.frame(phase: 2, key: true)
        let units = try AnnexB.units(in: next.data)
        let config = units.filter { VideoCodec.h264.parameterSet($0) != nil }.reduce(into: Data()) { $0 += Data([0,0,0,1]) + $1 }
        let before = peer.observations.get().count, wanted = requests.get()
        output.append(config, codec: .h264, keyframe: false)
        try peer.wait("new parameters require keyframe") { requests.get() > wanted }
        try assertPaused("new parameters cannot repeat old picture")
        append(next)
        try peer.wait("new resolution fits; first recovered picture is IDR") {
            peer.observations.get().dropFirst(before).contains { $0.phase == 2 && $0.key && abs($0.inset - 85) <= 3 }
        }
        let changed = requests.get()
        for _ in 0..<20 { output.append(Data(), codec: .h265, keyframe: false) }
        try peer.wait("codec change requests H.264") { requests.get() > changed }
        try assertPaused("codec change suspends output")
        let boundary = peer.observations.get().count
        append(try replacement.frame(phase: 0, key: true))
        try peer.wait("H.264 resumes after codec change") { peer.observations.get().dropFirst(boundary).contains { $0.phase == 0 && $0.key } }
        // Deliver a valid burst faster than decoding to exhaust the six input slots.
        let burst = try (0..<60).map { _ in try replacement.frame(phase: 0) }
        let beforeBurst = requests.get()
        for frame in burst { append(frame) }
        try peer.wait("input overflow requests a recovery IDR") { requests.get() > beforeBurst }
        try assertPaused("a dropped reference picture suspends the obsolete sequence")
        let drained = peer.observations.get().count
        append(try replacement.frame(phase: 3, key: true))
        try peer.wait("input overflow recovers with fresh IDR") {
            peer.observations.get().dropFirst(drained).contains { $0.phase == 3 && $0.key }
        }
        peer.stopping.set(true)
        output.stop()
        let restarted = VideoPeer()
        DispatchQueue.global().async { restarted.receive(control: c, video: v) }
        output.start(localAddress: "127.0.0.1", targetAddress: "127.0.0.1", device: nil, profile: .kove450RRManIsland2,
            eryaVideoPort: try v.localPort, eryaControlPort: try c.localPort, onState: { _ in }, onLog: { _ in },
            requestKeyframe: {})
        append(try source.frame(phase: 2, key: true))
        try expect(peer.done.wait(timeout: .now() + 3) == .success, "stop closes previous video peer")
        if let error = peer.failure.get() { throw error }
        try restarted.wait("immediate restart outputs only the new session") { restarted.observations.get().count >= 3 }
        restarted.stopping.set(true)
        output.stop()
        try expect(restarted.done.wait(timeout: .now() + 3) == .success, "restarted peer closes")
        if let error = restarted.failure.get() { throw error }
        let afterRestart = restarted.observations.get()
        try expect(afterRestart.first?.key == true && afterRestart.allSatisfy { $0.phase == 2 }, "restart starts with a fresh IDR")
        print(String(format: "PASS media: %d decoded AUs, %d IDRs; updating quadrants, orientation/fit, static page, changed parameters, decoder/codec/overflow recovery, stop and immediate restart; %.1f FPS in the initial Mac interval",
                     peer.observations.get().count, peer.observations.get().filter(\.key).count, measured))
    }
}
