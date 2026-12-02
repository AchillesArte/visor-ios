import Foundation
import Crypto
#if canImport(Security) && !os(Windows)
import Security
#endif

/// Seals with AES-256-GCM under one key: `VKS1` + nonce(12) + ciphertext + tag(16). Platform-neutral, so it is tested
/// on Windows; on iOS the key lives in the Keychain (KeychainIdentitySealer), the role DPAPI plays on Windows.
public struct AesGcmIdentitySealer: IdentitySealer {
    static let MAGIC: [UInt8] = Array("VKS1".utf8)
    private let key: SymmetricKey

    public init(key: SymmetricKey) { self.key = key }

    public func seal(_ plain: [UInt8]) throws -> [UInt8] {
        let box = try AES.GCM.seal(plain, using: key)
        guard let combined = box.combined else { throw CocoaError(.fileWriteUnknown) }
        return Self.MAGIC + [UInt8](combined)
    }

    public func unseal(_ blob: [UInt8]) throws -> [UInt8] {
        guard blob.count >= Self.MAGIC.count + 12 + 16, Array(blob.prefix(4)) == Self.MAGIC else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let box = try AES.GCM.SealedBox(combined: Data(blob.dropFirst(4)))
        return [UInt8](try AES.GCM.open(box, using: key))
    }
}

#if canImport(Security) && !os(Windows)
/// The iOS sealer: a 256-bit key created once and kept in the Keychain for this device only, readable after the first
/// unlock (so a background reconnect can unseal). No entitlement is needed: the app's default access group is used.
public struct KeychainIdentitySealer: IdentitySealer {
    public static let SERVICE = "com.danielsaunders.visor.identity"
    private let inner: AesGcmIdentitySealer

    public init(account: String = "store-key") throws {
        inner = AesGcmIdentitySealer(key: try Self.key(account))
    }

    public func seal(_ plain: [UInt8]) throws -> [UInt8] { try inner.seal(plain) }
    public func unseal(_ blob: [UInt8]) throws -> [UInt8] { try inner.unseal(blob) }

    static func key(_ account: String) throws -> SymmetricKey {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SERVICE,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecSuccess, let data = out as? Data, data.count == 32 { return SymmetricKey(data: data) }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        let fresh = SymmetricKey(size: .bits256)
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SERVICE,
                                  kSecAttrAccount as String: account,
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                  kSecValueData as String: fresh.withUnsafeBytes { Data($0) }]
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        return fresh
    }
}

public struct KeychainError: Error, Equatable { public let status: OSStatus }
#endif
