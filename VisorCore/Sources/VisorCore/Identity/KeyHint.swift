/// Ported from core/identity KeyHint.kt: device keys, raw public keys and AirShield key hints.

/// The 64 raw bytes, X then Y, of the EC key in a device certificate, as svc36's IdentityResponse carries it.
/// Nil when the JDK would refuse the certificate, or its key is not EC, or its coordinates do not fit 32 bytes.
public func devicePublicKey(_ certDer: [UInt8]) -> [UInt8]? {
    guard let key = try? JavaKeyRead.certificateKey(certDer) else { return nil }
    return point64(key)
}

/// A P-256 public key as 64 raw bytes, from raw, 0x04-prefixed or DER (SubjectPublicKeyInfo) form.
/// Like the Kotlin, the point is not checked to lie on the curve, and a SubjectPublicKeyInfo of another named curve
/// with coordinates of at most 32 bytes gives its coordinates, left padded.
public func rawPublicKey(_ encoded: [UInt8]) -> [UInt8]? {
    if encoded.count == 64 { return encoded }
    if encoded.count == 65 && encoded[0] == 0x04 { return Array(encoded[1..<65]) }
    guard let key = try? JavaKeyRead.x509EncodedEC(encoded) else { return nil }
    return point64(key)
}

private func point64(_ key: JavaKeyRead.ECPoint) -> [UInt8]? {
    guard key.fieldBytes != nil, let x = to32(key.x), let y = to32(key.y) else { return nil }
    return x + y
}

/// BigInteger(1, bytes).to32(): 32 bytes, big endian, left padded; nil when the value needs more.
func to32(_ magnitude: [UInt8]) -> [UInt8]? {
    let trimmed = magnitude.drop { $0 == 0 }
    guard trimmed.count <= 32 else { return nil }
    return [UInt8](repeating: 0, count: 32 - trimmed.count) + trimmed
}

/// Whether [hint] names [publicKey], as AirShield's HintMatcher reads it: a salt as long as the high nibble of its
/// first byte plus one (none when that byte is below 0x10), then the start of SHA256(SHA256(key) ‖ salt).
public func keyHintMatches(_ hint: [UInt8], _ publicKey: [UInt8]) -> Bool {
    guard let first = hint.first, publicKey.count == 64 else { return false }
    let saltSize = first > 0x0F ? Int(first >> 4) + 1 : 0
    let rest = hint.count - saltSize
    guard rest > 0 && rest <= 32 else { return false }
    return Array(hintDigest(publicKey, Array(hint[0..<saltSize])).prefix(rest)) == Array(hint[saltSize...])
}

public struct KeyHintError: Error, Equatable, CustomStringConvertible {
    public let description: String
}

/// A 12-byte key hint for [publicKey], 64 raw bytes: a fresh 4-byte salt from [randomBytes], its first byte's high
/// nibble 3 so the Display reads its length, then the first 8 bytes of SHA256(SHA256(key) ‖ salt).
public func keyHint(_ publicKey: [UInt8], randomBytes: (Int) -> [UInt8] = secureRandomBytes) throws -> [UInt8] {
    guard publicKey.count == 64 else {
        throw KeyHintError(description: "a key hint needs the 64-byte key, got \(publicKey.count)")
    }
    var salt = randomBytes(4)
    salt[0] = 0x30 | (salt[0] & 0x0F)
    return salt + hintHash(publicKey, salt)
}

/// SHA256(SHA256(key) ‖ salt)[:8]: a key hint's hash, and the key tag a constellation manifest names a peer by.
func hintHash(_ publicKey: [UInt8], _ salt: [UInt8]) -> [UInt8] { Array(hintDigest(publicKey, salt).prefix(8)) }

private func hintDigest(_ publicKey: [UInt8], _ salt: [UInt8]) -> [UInt8] { SHA256.hash(SHA256.hash(publicKey) + salt) }

/// Bytes from the system's secure random source.
public func secureRandomBytes(_ count: Int) -> [UInt8] {
    var g = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: 0...255, using: &g) }
}
