import Foundation
import CryptoKit

// Touch is outside the video lifecycle exercised here. No UI, credentials or vehicle.
enum CarPlayInfo {
    struct TouchContact {}
    enum HID { static let touch = "test" }
    static func touchReport(_ contacts: [TouchContact]) -> Data { Data() }
}

private struct Failure: Error { let message: String }
private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(message: message) }
}
private struct Change: Equatable {
    let id: UUID
    let active: Bool
}
@main struct Kove450RRSourceSmoke {
    static func main() throws {
        let queue = DispatchQueue(label: "test.carplay.video")
        let lease = KoveVideoSourceLease()
        let session = CarPlayMediaSession(queue: queue, secret: SymmetricKey(size: .bits256),
                                          peerAddress: "127.0.0.1", audioEnabled: false, hevc: false)
        let notified = DispatchSemaphore(value: 0)
        var changes: [Change] = []
        session.onVideoSourceState = { id, active in
            changes.append(.init(id: id, active: active))
            if active { _ = lease.begin(id) } else { _ = lease.end(id) }
            notified.signal()
        }
        defer { queue.sync { session.stop() } }
        func plist(_ value: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        }
        func setup(_ stream: Int) throws -> UInt16 {
            try queue.sync {
                let data = try session.setup(plist(["streams": [["type": 110, "streamConnectionID": stream]]]))
                let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                guard let port = (dictionary?["streams"] as? [[String: Any]])?.first?["dataPort"] as? NSNumber
                    else { throw Failure(message: "no video port") }
                return port.uint16Value
            }
        }
        func connect(_ port: UInt16) throws -> TailingSocket {
            let socket = try TailingSocket.create()
            try socket.connect(localIP: "127.0.0.1", remoteIP: "127.0.0.1", port: port)
            return socket
        }
        var index = 0
        @discardableResult func next(_ active: Bool, id: UUID? = nil) throws -> UUID {
            try expect(notified.wait(timeout: .now() + 3) == .success, "missing lifecycle transition \(index)")
            let change = queue.sync { changes[index] }
            try expect(change.active == active && (id == nil || change.id == id), "unexpected owner or transition")
            index += 1
            return change.id
        }
        _ = try queue.sync { try session.setup(plist(["timingPort": 0])) }
        let port = try setup(1)
        let first = try connect(port), a = try next(true)
        Thread.sleep(forTimeInterval: 0.3)
        let audioOnly = try queue.sync { try session.teardown(plist(["streams": [["type": 100]]])) }
        try expect(!audioOnly && lease.accepts(a) && queue.sync { changes.count } == 1, "quiet video and audio-only TEARDOWN")
        first.close(); try next(false, id: a)
        try expect(!lease.accepts(a), "video EOF releases cached source")
        let resumed = try connect(port); try next(true, id: a)
        let replacementPort = try setup(2); try next(false, id: a)
        let second = try connect(replacementPort), b = try next(true)
        try expect(a != b && lease.accepts(b), "fresh SETUP has a different owner")
        resumed.close()
        queue.sync {}
        try expect(lease.accepts(b) && lease.end(a) == nil, "late close cannot invalidate replacement")
        let videoOnly = try queue.sync { try session.teardown(plist(["streams": [["type": 110]]])) }
        try next(false, id: b); second.close()
        try expect(!videoOnly && !lease.accepts(b), "video-only TEARDOWN")
        let third = try connect(setup(3)), c = try next(true)
        var invalidHeader = Data(count: 128); invalidHeader[3] = 1
        try third.write(invalidHeader); try next(false, id: c); third.close()
        let fourth = try connect(setup(4)), d = try next(true)
        let ended = try queue.sync { try session.teardown(Data()) }
        try next(false, id: d); fourth.close()
        try expect(ended && !lease.accepts(nil), "entire media teardown")
        _ = try queue.sync { try session.setup(plist(["timingPort": 0])) }
        let fifth = try connect(setup(5)), e = try next(true)
        queue.sync { session.stop(); session.stop() } // receiver's terminal control-connection path
        try next(false, id: e); fifth.close()
        try expect(queue.sync { changes.count } == index, "no duplicate end callback")
        let old = lease.begin(a), current = lease.begin(b)
        try expect(!lease.isCurrent(old) && lease.isCurrent(current) && lease.end(a) == nil, "old UI callback ignored")
        guard let waiting = lease.end(b) else { throw Failure(message: "missing end token") }
        try expect(!lease.isCurrent(current) && lease.isCurrent(waiting), "old projecting state after stop")
        lease.invalidate()
        try expect(!lease.isCurrent(waiting) && !lease.accepts(b), "receiver restart invalidates all outstanding callbacks")
        print("PASS source: actual media SETUP, quiet socket, audio/video/full TEARDOWN, EOF, replacement, malformed stream, explicit stop and stale callbacks")
    }
}
