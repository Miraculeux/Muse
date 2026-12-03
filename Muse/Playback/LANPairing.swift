import CryptoKit
import Foundation
import Security

struct LANPairing {
    let key: Curve25519.KeyAgreement.PrivateKey
    var id: String { key.publicKey.rawRepresentation.base64EncodedString() }

    static func load(service: String) throws -> Self {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: "device"]
        var result: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data {
            return try Self(key: .init(rawRepresentation: bytes))
        }
        guard status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let key = Curve25519.KeyAgreement.PrivateKey()
        var entry = query
        entry[kSecValueData as String] = key.rawRepresentation
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(entry as CFDictionary, nil)
        guard added == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(added)) }
        return Self(key: key)
    }

    struct Channel {
        let sendKey: SymmetricKey, receiveKey: SymmetricKey
        func seal(_ bytes: Data) throws -> Data { try ChaChaPoly.seal(bytes, using: sendKey).combined }
        func open(_ bytes: Data) throws -> Data {
            try ChaChaPoly.open(.init(combined: bytes), using: receiveKey)
        }
    }

    func channel(peerID: String, localNonce: Data, remoteNonce: Data) throws -> Channel {
        guard let pub = Data(base64Encoded: peerID), pub.count == 32, peerID != id,
              localNonce.count == 32, remoteNonce.count == 32 else { throw CryptoKitError.incorrectParameterSize }
        let shared = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: pub))
        func derive(_ salt: Data, _ sender: Data) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                           sharedInfo: Data("Muse LAN pairing v1".utf8) + sender, outputByteCount: 32)
        }
        return Channel(sendKey: derive(localNonce + remoteNonce, key.publicKey.rawRepresentation),
                       receiveKey: derive(remoteNonce + localNonce, pub))
    }
}
