import Crypto

/// ECDH helpers on secp256r1 (NIST P-256). Ported from core/protocol/Ecdh.kt.
/// Wire form of a public key: 64 raw bytes of x ‖ y. Shared secret: raw X coordinate (32 bytes).
public enum VisorCryptoError: Error, Equatable {
    case badLength(String)
    case invalidKey(String)
}

public struct EphemeralKeyPair {
    public let privateKey: P256.KeyAgreement.PrivateKey
    public let publicKey64: [UInt8]
    public init(privateKey: P256.KeyAgreement.PrivateKey, publicKey64: [UInt8]) {
        self.privateKey = privateKey; self.publicKey64 = publicKey64
    }
}

public enum Ecdh {
    static let coordinateBytes = 32

    public static func generateEphemeral() -> EphemeralKeyPair {
        let key = P256.KeyAgreement.PrivateKey()
        return EphemeralKeyPair(privateKey: key, publicKey64: rawFromPublicKey(key.publicKey))
    }

    /// Rebuild a private key from its 32-byte big-endian scalar.
    public static func privateKeyFromScalar(_ scalar: [UInt8]) throws -> P256.KeyAgreement.PrivateKey {
        guard scalar.count == coordinateBytes else {
            throw VisorCryptoError.badLength("private scalar must be 32 bytes, got \(scalar.count)")
        }
        do { return try P256.KeyAgreement.PrivateKey(rawRepresentation: scalar) }
        catch { throw VisorCryptoError.invalidKey("private scalar out of range") }
    }

    /// Reconstruct a public key from 64 raw bytes of x ‖ y (rejects points off the curve).
    public static func publicKeyFromRaw(_ peerPublic64: [UInt8]) throws -> P256.KeyAgreement.PublicKey {
        guard peerPublic64.count == 64 else {
            throw VisorCryptoError.badLength("peer public key must be 64 bytes, got \(peerPublic64.count)")
        }
        do { return try P256.KeyAgreement.PublicKey(rawRepresentation: peerPublic64) }
        catch { throw VisorCryptoError.invalidKey("peer public key is not on P-256") }
    }

    public static func rawFromPublicKey(_ key: P256.KeyAgreement.PublicKey) -> [UInt8] {
        Array(key.rawRepresentation)
    }

    public static func computeSharedSecret(_ privateKey: P256.KeyAgreement.PrivateKey, peerPublic64: [UInt8]) throws -> [UInt8] {
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKeyFromRaw(peerPublic64))
        return shared.withUnsafeBytes { Array($0) }
    }
}
