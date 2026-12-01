import Foundation

func cfmotoNegotiationSmoke() throws {
    func body(_ width: UInt16, _ height: UInt16, _ fps: UInt32 = 30, _ codec: UInt32 = 2) -> Data {
        var data = Data(); data.appendLE(width); data.appendLE(height); data.appendLE(fps); data.appendLE(codec); return data
    }
    let five = try PxcConnection.validatedMediaSize(body(800, 386))
    precondition(five.width == 800 && five.height == 386 && five.fps == 30)
    let zeroFive = try PxcConnection.captureConfiguration(body(800, 386, 0))
    precondition(zeroFive.size.fps == 25 && zeroFive.size.height == 386)
    let six = try PxcConnection.validatedMediaSize(body(1024, 515))
    precondition(six.width == 1024 && six.height == 516)
    let zero = try PxcConnection.captureConfiguration(body(1024, 515, 0))
    precondition(zero.size.fps == 30 && zero.size.height == 516)
    let otherEncoder = try PxcConnection.captureConfiguration(body(1024, 515, 30, 1))
    precondition(otherEncoder.encoder == 1)
    let defaultEncoder = try PxcConnection.captureConfiguration(body(800, 386, 30, 0))
    precondition(defaultEncoder.encoder == 2)
    let short = try PxcConnection.captureConfiguration(Data(body(800, 386).prefix(4)))
    precondition(short.size.width == 800 && short.size.height == 386 && short.size.fps == 25 && short.encoder == 2)
    let unusualFPS = try PxcConnection.captureConfiguration(body(800, 386, UInt32.max))
    precondition(unusualFPS.size.fps == 25)
    // CONFIG_CAPTURE request and successful reply from the NS150LA instrument.
    let hondaBody = Data([0xc0, 0x01, 0x80, 0x01, 0, 0, 0, 0, 2, 0, 0, 0]
        + Array(repeating: 0, count: 17) + [1])
    let honda = try PxcConnection.captureConfiguration(hondaBody, variant: .ns150la)
    precondition(honda.size == .init(width: 448, height: 384, fps: 30))
    precondition(honda.replyPayload == Data([3, 0, 0, 0, 0xc0, 1, 0x80, 1]))
    let standard = try PxcConnection.captureConfiguration(hondaBody)
    precondition(standard.replyPayload == Data([2, 0, 0, 0, 0xc0, 1, 0x80, 1, 1]))
    let ns125Body = body(800, 480, 0)
    let ns125 = try PxcConnection.captureConfiguration(ns125Body, variant: .ns125la)
    precondition(ns125.size == .init(width: 800, height: 480, fps: 24))
    precondition(ns125.replyPayload == Data([3, 0, 0, 0, 0x20, 3, 0xe0, 1]))
    let ns125Extended = try PxcConnection.captureConfiguration(ns125Body + Data(repeating: 0, count: 17) + Data([1]), variant: .ns125la)
    precondition(ns125Extended.replyPayload == ns125.replyPayload + Data([1]))
    let unchanged = try PxcConnection.captureConfiguration(ns125Body)
    precondition(unchanged.size.fps == 30 && unchanged.replyPayload.count == 9)
    let hondaIdentity = try NS150LAIdentity.generate()
    let hondaProof = try hondaIdentity.sign("ns150la-fixture")
    precondition(hondaProof.count == 128)
    try hondaIdentity.verify(hondaProof, huid: "ns150la-fixture")
    try ns150laIdentityPersistenceSmoke()
    let initial = "192.0.2.2"
    precondition(PxcConnection.ns150laRetryAddress(initial: initial, current: "192.0.2.3") == "192.0.2.3")
    precondition(PxcConnection.ns150laRetryAddress(initial: initial, current: nil) == nil)
    precondition(PxcConnection.ns150laRetryAddress(initial: initial, current: "198.51.100.2") == nil)
    precondition(PxcConnection.ns150laRetryAddress(initial: initial, current: "192.0.2.1") == nil)
    for invalid in [Data(), Data([0, 4, 0]), body(0, 480), body(65535, 480), body(800, 0)] {
        do { _ = try PxcConnection.validatedMediaSize(invalid); fatalError("Accepted invalid PXC media configuration") }
        catch TailingError.protocolFailure { }
    }
    print("PASS: 春风媒体配置长度、尺寸、默认帧率、短配置、编码字段兼容与尺寸安全边界")
}

private func ns150laIdentityPersistenceSmoke() throws {
    var keychain: Data?
    var backup: Data?
    func load() throws -> TailingIdentity {
        try NS150LAIdentity.resolve(readKeychain: { keychain }, saveKeychain: { keychain = $0; return true },
                                    readBackup: { backup }, saveBackup: { backup = $0 })
    }
    let first = try load()
    let publicKey = try first.publicKey()
    precondition(keychain != nil && keychain == backup)
    backup = nil // Upgrade from the previous version, which only wrote Keychain.
    let upgrade = try load()
    let upgradePublicKey = try upgrade.publicKey()
    precondition(upgrade.phoneID == first.phoneID && upgradePublicKey == publicKey && keychain == backup)
    keychain = nil // Same app container, a different signing access group.
    let recovered = try load()
    let recoveredPublicKey = try recovered.publicKey()
    precondition(recovered.phoneID == first.phoneID && recoveredPublicKey == publicKey && keychain == backup)
    let firstBackup = backup
    keychain = nil
    let concurrent = try NS150LAIdentity.resolve(readKeychain: { keychain }, saveKeychain: { _ in
        keychain = firstBackup
        return false
    }, readBackup: { backup }, saveBackup: { _ in fatalError("Existing recovery copy must not be overwritten") })
    precondition(concurrent.phoneID == first.phoneID)
    keychain = nil
    backup = nil
    let second = try load()
    precondition(second.phoneID != first.phoneID)
    backup = firstBackup
    do {
        _ = try load()
        fatalError("Conflicting identities must not silently replace a paired identity")
    } catch TailingError.protocolFailure { }
    keychain = nil
    backup = Data([0xff])
    do {
        _ = try load()
        fatalError("A corrupt recovery record must not be overwritten with a fresh identity")
    } catch TailingError.protocolFailure { }
    precondition(keychain == nil && backup == Data([0xff]))
    print("PASS: NS150LA first install, Keychain-only upgrade, container recovery and identity conflict protection")
}

func zeehoAE6SizeSmoke() throws {
    for height in [480, 488] {
        let size = try Zeeho62MediaSize.negotiate(width: 1024, height: height)
        precondition(size == .standard)
    }
    let ae6 = try Zeeho62MediaSize.negotiate(width: 1024, height: 484)
    precondition(ae6.width == 1024 && ae6.height == 484)
    for (width, height) in [(1024, 515), (1024, 483), (800, 484), (0, 484)] {
        do { _ = try Zeeho62MediaSize.negotiate(width: width, height: height); fatalError("Unsupported legacy size accepted") }
        catch TailingError.protocolFailure { }
    }
    print("PASS: AE6 native 1024×484; old 480/488 mapping; spring/odd sizes isolated")
}
