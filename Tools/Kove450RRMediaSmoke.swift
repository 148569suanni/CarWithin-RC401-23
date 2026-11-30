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
    func set(_ value: T) { lock.lock(); self.value = value; lock.unlock() }
}
struct CfmotoProfile { let width: Int; let height: Int; let fps: Int; let bitrate: Int; let label: String; var discoversEasyConn = false }
struct ConfigurationError: Error { let message: String; init(_ message: String) { self.message = message } }
final class ThinkerRideBLE {
    func connect(id: UUID, byteCat: Bool, ready: @escaping () -> Void, failure: @escaping (String) -> Void) { fatalError("Wrong transport") }
    func stop() {}
}

/// Exercise the actual MotorcycleOutput decode -> fit -> H264Encoder -> new TCP sender.
/// Source is synthetic red/blue, never captured user content. No signing or identities used.
@main struct Kove450RRMediaSmoke {
    static func main() throws {
        var input: CVPixelBuffer?
        try expect(CVPixelBufferCreate(nil, 960, 544, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &input) == kCVReturnSuccess, "input allocation")
        guard let input else { throw Failure(message: "input") }
        CVPixelBufferLockBaseAddress(input, [])
        let stride = CVPixelBufferGetBytesPerRow(input), base = CVPixelBufferGetBaseAddress(input)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<544 { for x in 0..<960 {
            let i = y * stride + x * 4
            base[i] = x < 480 ? 0 : 255; base[i + 1] = 0; base[i + 2] = x < 480 ? 255 : 0; base[i + 3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(input, [])
        let encoded = Box<Result<H264EncodedFrame, Error>?>(nil)
        let source = try H264Encoder(width: 960, height: 544, fps: 30, bitrate: 2_000_000) { encoded.set($0) }
        try source.encode(input, presentationTime: .zero, forceKeyframe: true); source.complete()
        guard let frame = try encoded.get()?.get() else { throw Failure(message: "source encoder returned no frame") }
        source.invalidate()

        let c = try TailingSocket.listening(localIP: "127.0.0.1", port: 0), v = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        let output = MotorcycleOutput(name: "kove-media-test")
        defer { output.stop(); c.close(); v.close() }
        let done = DispatchSemaphore(value: 0), peerError = Box<Error?>(nil)
        DispatchQueue.global().async {
            defer { done.signal() }
            do {
                let cp = try c.accept(remoteIP: "127.0.0.1"), vp = try v.accept(remoteIP: "127.0.0.1")
                defer { cp.close(); vp.close() }
                try expect(vp.readExactly(16) == Kove450RRProtocol.start(), "media start")
                try vp.write(Data([0x4f,0x4b,0x80,2,0x60,1,0x80,2,0x60,1,30,0xd0,7]))
                var sets = VideoParameterSets(codec: .h264), decoder: TailingH264Decoder?
                let image = Box<CVPixelBuffer?>(nil), decodeError = Box<Error?>(nil)
                var stream = Data(), pictures = 0, keys = 0, previous: UInt32?
                var frameTimes: [UInt32] = []
                defer { decoder?.invalidate() }
                while pictures < 40 {
                    let header = try vp.readExactly(12, timeout: 10)
                    let length = Int(header.uint32LE(8))
                    try expect(length <= 2 * 1024 * 1024 && header[4..<8].allSatisfy { $0 == 0 }, "wire envelope")
                    let body = try vp.readExactly(length)
                    if header[3] == 6 { continue }
                    try expect(header[3] == 0, "H264 function")
                    let units = try AnnexB.units(in: Data(body.dropFirst(4)))
                    try expect(units.count == 1, "one NAL per packet")
                    let unit = units[0], type = unit[0] & 31
                    stream.append(body.dropFirst(4))
                    if type == 7 {
                        try expect(unit[1] == 77 && unit[3] == 30, "actual encoder Main Level 3.0")
                    }
                    if VideoCodec.h264.parameterSet(unit) != nil { sets.absorb(unit); continue }
                    if type != 1 && type != 5 { continue }
                    let stamp = body.uint32LE(0)
                    if let previous { try expect(stamp &- previous > 0 && stamp &- previous < 2000, "monotonic millisecond timestamp") }
                    previous = stamp; frameTimes.append(stamp)
                    if type == 5 { keys += 1 }
                    if decoder == nil {
                        try expect(type == 5 && sets.isComplete, "SPS/PPS before first IDR")
                        decoder = try TailingH264Decoder(configuration: sets.decoderConfigurationRecord(),
                            output: { image.set($0) }, failure: { decodeError.set($0) })
                    }
                    try decoder!.decode(AnnexB.lengthPrefixed([unit]), presentationTimeMicroseconds: Int64(pictures) * 33333, isKeyframe: type == 5)
                    decoder!.waitForFrames()
                    if let error = decodeError.get() { throw error }
                    guard let decoded = image.get() else { throw Failure(message: "decoded frame missing") }
                    try expect(CVPixelBufferGetWidth(decoded) == 640 && CVPixelBufferGetHeight(decoded) == 352, "actual output 640x352")
                    if pictures == 0 { try verifyColors(decoded) }
                    pictures += 1
                }
                try expect(keys >= 2, "periodic recovery IDR")
                let fps = Double(pictures - 1) * 1000 / Double(frameTimes.last! &- frameTimes.first!)
                print(String(format: "PASS media: actual MotorcycleOutput -> TCP -> decoder; Main@3.0 640x352; colors/letterbox; %d pictures, %d IDRs, %.1f FPS on this Mac", pictures, keys, fps))
                if CommandLine.arguments.count > 1 { try stream.write(to: URL(fileURLWithPath: CommandLine.arguments[1])) }
            } catch { peerError.set(error) }
        }
        output.start(localAddress: "127.0.0.1", targetAddress: "127.0.0.1", device: nil, profile: .kove450RRManIsland2,
            eryaVideoPort: try v.localPort, eryaControlPort: try c.localPort, onState: { _ in }, onLog: { print($0) }, requestKeyframe: {})
        output.append(frame.data, codec: .h264, keyframe: true)
        try expect(done.wait(timeout: .now() + 20) == .success, "media pipeline timeout")
        if let error = peerError.get() { throw error }
    }
    private static func verifyColors(_ image: CVPixelBuffer) throws {
        let context = CIContext(options: [.useSoftwareRenderer: true])
        var pixels = [UInt8](repeating: 0, count: 640 * 352 * 4)
        pixels.withUnsafeMutableBytes { p in
            context.render(CIImage(cvPixelBuffer: image), toBitmap: p.baseAddress!, rowBytes: 640 * 4,
                bounds: CGRect(x: 0, y: 0, width: 640, height: 352), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        let left = (176 * 640 + 100) * 4, right = (176 * 640 + 540) * 4, edge = (176 * 640 + 2) * 4
        try expect(pixels[left] > 220 && pixels[left + 2] < 35 && pixels[right + 2] > 220 && pixels[right] < 35, "red/blue orientation")
        try expect(pixels[edge] < 25 && pixels[edge + 1] < 25 && pixels[edge + 2] < 25, "aspect-fit black edge")
    }
}
