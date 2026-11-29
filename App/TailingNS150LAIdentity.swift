import Foundation
import Security

// Keep the NS150LA PXC identity separate from the shared legacy 2048-bit identity.
enum NS150LAIdentity {
    static func load() throws -> TailingIdentity {
        let service = (Bundle.main.bundleIdentifier ?? "com.hanlinzhou.SameDeviceCarPlayPoC") + ".tailing.identity.v1.rsa1024"
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: "identity"]
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var stored: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &stored)
        if status == errSecSuccess {
            guard let data = stored as? Data,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: String],
                  let id = object["phoneID"], UUID(uuidString: id) != nil,
                  let encoded = object["key"], let bytes = Data(base64Encoded: encoded) else {
                throw TailingError.protocolFailure(CWL("本机身份存储损坏"))
            }
            var error: Unmanaged<CFError>?
            guard let key = SecKeyCreateWithData(bytes as CFData,
                [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, &error) else {
                throw error!.takeRetainedValue()
            }
            return TailingIdentity(key: key, phoneID: id)
        }
        guard status == errSecItemNotFound else { throw TailingError.system(CWL("读取本机身份"), status) }
        let identity = try generate()
        var error: Unmanaged<CFError>?
        guard let bytes = SecKeyCopyExternalRepresentation(identity.key, &error) else { throw error!.takeRetainedValue() }
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = try TailingProtocol.json([
            "phoneID": identity.phoneID, "key": (bytes as Data).base64EncodedString()
        ])
        let saved = SecItemAdd(item as CFDictionary, nil)
        // 两个同时启动的会话不能各用一个新身份。
        if saved == errSecDuplicateItem { return try load() }
        guard saved == errSecSuccess else { throw TailingError.system(CWL("保存本机身份"), saved) }
        return identity
    }

    static func generate() throws -> TailingIdentity {
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 1024
        ] as CFDictionary, &error) else { throw error!.takeRetainedValue() }
        return TailingIdentity(key: key, phoneID: UUID().uuidString)
    }
}
