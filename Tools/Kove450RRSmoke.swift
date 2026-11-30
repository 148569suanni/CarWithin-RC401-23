import Foundation

private enum Failure: Error { case failed(String) }
private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure.failed(message) }
}
private func rejects(_ message: String, _ action: () throws -> Void) throws {
    do { try action() } catch { return }
    throw Failure.failed(message)
}
private func hex(_ s: String) -> Data { Data(s.split(separator: " ").map { UInt8($0, radix: 16)! }) }
private final class Box<T>: @unchecked Sendable {
    let lock = NSLock(); var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ value: T) { lock.lock(); self.value = value; lock.unlock() }
}
struct CfmotoProfile {
    let width: Int; let height: Int; let fps: Int; let bitrate: Int; let label: String; var discoversEasyConn = false
}

@main struct Kove450RRTests {
    // Capability/parameter-set bytes only. No original video, account or location data.
    static let ok = hex("4F 4B 80 02 60 01 80 02 60 01 1E D0 07")
    static let sample = hex("00 00 00 01 27 4D 00 1E AB 40 50 16 C8 00 00 01 28 EE 3C 80 00 00 00 01 65 88")
    static func parse(_ bytes: Data) throws -> Kove450RRProtocol.Reply {
        var input = bytes
        return try Kove450RRProtocol.read { n in
            defer { input = Data(input.dropFirst(n)) }
            return Data(input.prefix(n))
        }
    }
    static func main() throws {
        try fixtures()
        try pushFlow()
        try handshakeFailure(legacy: false)
        try handshakeFailure(legacy: true)
        try handshakeTimeouts()
        try cancellation()
        print("PASS KOVE450RR: captured OK/per-NAL fixtures, bounds, isolated preset, fragmented TCP, 15s without ACK, periodic messages, EOF, rejection, legacy 420 guard, handshake deadlines/cancellation, stalled-write cancellation")
    }
    static func fixtures() throws {
        guard case .parameters(let p) = try parse(ok) else { throw Failure.failed("OK") }
        try p.validate()
        try expect(p.rawTail == 2000 && p.fps == 30 && p.landscapeHeight == 352, "capture fields")
        for index in [2, 4, 6, 8, 10, 11] {
            var bad = ok; bad[index] ^= 1
            try rejects("unobserved capability rejected") {
                if case .parameters(let p) = try parse(bad) { try p.validate() }
            }
        }
        for length in 0..<ok.count { try rejects("truncated OK") { _ = try parse(Data(ok.prefix(length))) } }
        try rejects("oversized event") { _ = try parse(hex("AA BB CC 0F 00 00 00 00 FF FF FF FF")) }
        try rejects("other protocol") { _ = try parse(hex("FE FE")) }
        try expect(Kove450RRProtocol.start() == hex("AA BB CC 04 00 00 00 00 04 00 00 00 60 01 80 02"), "source short/long edges")
        try expect(Kove450RRProtocol.periodic() == hex("AA BB CC 06 00 00 00 00 04 00 00 00 80 02 60 01"), "landscape source dimensions")
        let result = try Kove450RRProtocol.video(sample, milliseconds: 0x12345678)
        let expected = hex("AA BB CC 00 00 00 00 00 11 00 00 00 78 56 34 12 00 00 00 01 27 4D 00 1E AB 40 50 16 C8 AA BB CC 00 00 00 00 00 0C 00 00 00 78 56 34 12 00 00 00 01 28 EE 3C 80 AA BB CC 00 00 00 00 00 0A 00 00 00 78 56 34 12 00 00 00 01 65 88")
        try expect(result.wire == expected && result.types == [7, 8, 5], "independent per-NAL fixture; shared timestamp; zero reserved header")
        for stamp in [UInt32(0), UInt32.max] {
            let wire = try Kove450RRProtocol.video(sample, milliseconds: stamp).wire
            try expect(wire[12..<16].allSatisfy { $0 == (stamp == 0 ? 0 : 255) }, "timestamp boundary")
        }
        for bad in [Data(), hex("00 00 00 02 65 88"), hex("00 00 01"), hex("00 00 01 FF"), Data(repeating: 0, count: 2 * 1024 * 1024)] {
            try rejects("invalid Annex-B") { _ = try Kove450RRProtocol.video(bad, milliseconds: 0) }
        }
        try expect(MotorcycleProfile.kove450RRManIsland2.transport == .kove450RRH264 && MotorcycleProfile.kove450RRManIsland2.usesEryaPorts, "independent transport")
        try expect(MotorcycleProfile.kove450RRManIsland2.width == 640 && MotorcycleProfile.kove450RRManIsland2.height == 352 && MotorcycleProfile.kove450RRManIsland2.fps == 30, "preset dimensions")
        try expect(MotorcycleProfile.koveInstrument.transport == .erya && MotorcycleProfile.koveInstrument.height == 480 && MotorcycleProfile.koveInstrument.fps == 10, "JPEG preset unchanged")
        try expect(MotorcycleProfile.kove450Rally.transport == .thinkerRide && MotorcycleProfile.kove625X.transport == .yunmo, "other KOVE transports unchanged")
    }
    static func pushFlow() throws {
        let control = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        let video = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        let connection = Kove450RRConnection(log: { _ in })
        defer { connection.close(); control.close(); video.close() }
        let done = DispatchSemaphore(value: 0), peerError = Box<Error?>(nil), count = Box(0)
        DispatchQueue.global().async {
            defer { done.signal() }
            do {
                let c = try control.accept(remoteIP: "127.0.0.1"), v = try video.accept(remoteIP: "127.0.0.1")
                defer { c.close(); v.close() }
                try expect(v.readExactly(16) == Kove450RRProtocol.start(), "start on video only")
                for byte in ok { try v.write(Data([byte])) } // TCP fragmentation
                var nals = 0, periodic = 0
                while nals < 6 {
                    let h = [UInt8](try v.readExactly(12, timeout: 20))
                    try expect(h[0..<3] == [0xaa, 0xbb, 0xcc][0..<3] && h[4..<8].allSatisfy { $0 == 0 }, "header")
                    let length = (0..<4).reduce(0) { $0 | Int(h[8 + $1]) << (8 * $1) }
                    let body = try v.readExactly(length)
                    if h[3] == 6 { periodic += 1; try expect(body == hex("80 02 60 01"), "periodic body") }
                    else { try expect(h[3] == 0 && body[4..<8] == hex("00 00 00 01"), "one NAL payload"); nals += 1 }
                }
                count.set(periodic)
                do { _ = try c.readExactly(1, timeout: 0.1); throw Failure.failed("unexpected control write") }
                catch TailingError.timeout(_) {} // control is receive-only
                // Closing peer sockets is the observed official teardown behavior.
            } catch { peerError.set(error) }
        }
        let size = try connection.start(local: "127.0.0.1", target: "127.0.0.1", videoPort: video.localPort, controlPort: control.localPort)
        try expect(size.0 == 640 && size.1 == 352, "negotiated output")
        try connection.send(sample, milliseconds: 0xfffffff0)
        Thread.sleep(forTimeInterval: 15) // exceed the old JPEG 12s ACK watchdog
        try connection.checkHealth()
        try connection.send(sample, milliseconds: 14_984)
        try expect(done.wait(timeout: .now() + 3) == .success, "peer complete")
        if let error = peerError.get() { throw error }
        try expect(count.get() >= 7 && count.get() <= 8, "2-second periodic, independent of frames")
        Thread.sleep(forTimeInterval: 0.1)
        try rejects("EOF ends session") { try connection.checkHealth() }
    }
    static func handshakeFailure(legacy: Bool) throws {
        let c = try TailingSocket.listening(localIP: "127.0.0.1", port: 0), v = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        let done = DispatchSemaphore(value: 0), peerError = Box<Error?>(nil)
        defer { c.close(); v.close() }
        DispatchQueue.global().async {
            defer { done.signal() }
            do {
                let cp = try c.accept(remoteIP: "127.0.0.1"), vp = try v.accept(remoteIP: "127.0.0.1")
                defer { cp.close(); vp.close() }
                _ = try vp.readExactly(16)
                var reply = ok
                if !legacy { reply[11] = 0xa4; reply[12] = 1 } // 420 cannot enable H.264
                try vp.write(reply)
                do { _ = try vp.readExactly(12, timeout: 2) } catch TailingError.closed {}
            } catch { peerError.set(error) }
        }
        if legacy {
            let connection = EryaConnection(log: { _ in }); defer { connection.close() }
            var rejected = false
            do { _ = try connection.start(local: "127.0.0.1", target: "127.0.0.1", videoPort: v.localPort, controlPort: c.localPort) }
            catch { rejected = error.localizedDescription.contains("420") && error.localizedDescription.contains("2000") }
            try expect(rejected, "legacy 420 validation remains active")
        } else {
            let connection = Kove450RRConnection(log: { _ in }); defer { connection.close() }
            try rejects("JPEG capability rejected by H264 dialect") {
                _ = try connection.start(local: "127.0.0.1", target: "127.0.0.1", videoPort: v.localPort, controlPort: c.localPort)
            }
        }
        try expect(done.wait(timeout: .now() + 3) == .success, "rejection closes sockets")
        if let error = peerError.get() { throw error }
    }
    static func cancellation() throws {
        let c = try TailingSocket.listening(localIP: "127.0.0.1", port: 0), v = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
        let connection = Kove450RRConnection(log: { _ in })
        let stopPeer = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0), sender = DispatchSemaphore(value: 0)
        let peerError = Box<Error?>(nil)
        defer { connection.close(); stopPeer.signal(); c.close(); v.close() }
        DispatchQueue.global().async {
            defer { done.signal() }
            do {
                let cp = try c.accept(remoteIP: "127.0.0.1"), vp = try v.accept(remoteIP: "127.0.0.1")
                defer { cp.close(); vp.close() }
                _ = try vp.readExactly(16); try vp.write(ok)
                _ = stopPeer.wait(timeout: .now() + 10) // deliberately stop reading video
            } catch { peerError.set(error) }
        }
        _ = try connection.start(local: "127.0.0.1", target: "127.0.0.1", videoPort: v.localPort, controlPort: c.localPort)
        DispatchQueue.global().async {
            defer { sender.signal() }
            let large = hex("00 00 00 01 65") + Data(repeating: 0x55, count: 1_800_000)
            do { for _ in 0..<100 { try connection.send(large, milliseconds: 0) } } catch {}
        }
        Thread.sleep(forTimeInterval: 0.2)
        let start = ProcessInfo.processInfo.systemUptime
        connection.close()
        try expect(ProcessInfo.processInfo.systemUptime - start < 1, "close interrupts stalled write")
        try expect(sender.wait(timeout: .now() + 2) == .success, "producer wakes on cancel")
        stopPeer.signal(); try expect(done.wait(timeout: .now() + 2) == .success, "peer closes")
        if let error = peerError.get() { throw error }
    }
    static func handshakeTimeouts() throws {
        // A silent peer, a truncated OK and cancellation before OK all must terminate.
        for mode in 0..<3 {
            let c = try TailingSocket.listening(localIP: "127.0.0.1", port: 0), v = try TailingSocket.listening(localIP: "127.0.0.1", port: 0)
            let connection = Kove450RRConnection(log: { _ in })
            let ready = DispatchSemaphore(value: 0), peerDone = DispatchSemaphore(value: 0), clientDone = DispatchSemaphore(value: 0)
            let clientError = Box<Error?>(nil), peerError = Box<Error?>(nil)
            defer { connection.close(); c.close(); v.close() }
            DispatchQueue.global().async {
                defer { peerDone.signal() }
                do {
                    let cp = try c.accept(remoteIP: "127.0.0.1"), vp = try v.accept(remoteIP: "127.0.0.1")
                    defer { cp.close(); vp.close() }
                    _ = try vp.readExactly(16)
                    if mode == 1 { try vp.write(Data([0x4f, 0x4b, 0x80])) }
                    ready.signal()
                    do { _ = try vp.readExactly(1, timeout: 10); throw Failure.failed("unexpected data before OK") }
                    catch TailingError.closed {}
                } catch { peerError.set(error); ready.signal() }
            }
            DispatchQueue.global().async {
                defer { clientDone.signal() }
                do { _ = try connection.start(local: "127.0.0.1", target: "127.0.0.1", videoPort: v.localPort, controlPort: c.localPort) }
                catch { clientError.set(error) }
            }
            try expect(ready.wait(timeout: .now() + 3) == .success, "timeout peer ready")
            if mode == 2 { connection.close() }
            try expect(clientDone.wait(timeout: .now() + (mode == 2 ? 1 : 10)) == .success, "handshake bounded")
            if mode == 2 {
                try expect(clientError.get() != nil, "cancel rejects handshake")
            } else {
                guard let error = clientError.get(), case TailingError.timeout(_) = error else { throw Failure.failed("expected handshake timeout") }
            }
            try expect(peerDone.wait(timeout: .now() + 2) == .success, "timeout closes peer")
            if let error = peerError.get() { throw error }
        }
    }
}
