import Crypto

/// Ported from core/identity Credentials.kt and the signing half of Trust.kt.

/// The PEM is not a key, or not a key of the right kind (Kotlin CredentialsException; messages kept).
public struct CredentialsError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The owner key: a P-256 private scalar.
///
/// Deliberate difference: the Kotlin reads any named-curve EC key and only fails when it signs (P-384, P-521) or not at
/// all (secp256k1, brainpoolP256r1: it then derives a P-256 public key but signs on the other curve, which nothing can
/// verify). This port refuses any curve but P-256 when it reads the key. It also refuses a scalar of zero or of at least
/// the group order, where the Kotlin fails later (a NullPointerException or InvalidKeyException) or derives the key of
/// the scalar modulo the order.
public struct OwnerKey: CustomStringConvertible {
    let signing: P256.Signing.PrivateKey

    public init(scalar: [UInt8]) throws {
        guard let s = to32(scalar) else { throw CredentialsError("the owner key is not a P-256 key") }
        do { signing = try P256.Signing.PrivateKey(rawRepresentation: s) }
        catch { throw CredentialsError("the owner key is not a valid P-256 key") }
    }

    /// The public key as 64 raw bytes, x then y.
    public var publicKey: [UInt8] { Array(signing.publicKey.rawRepresentation) }

    /// Never the key.
    public var description: String { "OwnerKey(hidden)" }

    /// A SHA-256 [digest] signed as the glasses check signatures: ECDSA over the digest as given, r then low s, 64 bytes.
    public func signDigest(_ digest: [UInt8]) throws -> [UInt8] {
        guard digest.count == 32 else { throw CredentialsError("a digest to sign is 32 bytes, got \(digest.count)") }
        let raw = Array(try signing.signature(for: RawDigest(bytes: digest)).rawRepresentation)
        return Array(raw[0..<32]) + lowS(Array(raw[32..<64]))
    }
}

/// The group order of P-256 and half of it.
let p256Order: [UInt8] = hexBytes("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
let p256HalfOrder: [UInt8] = hexBytes("7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8")

/// s, or n − s when s is above n/2 (both 32 bytes, big endian).
func lowS(_ s: [UInt8]) -> [UInt8] {
    guard s.lexicographicallyPrecedes(p256HalfOrder) == false, s != p256HalfOrder else { return s }
    var out = [UInt8](repeating: 0, count: 32)
    var borrow = 0
    for i in stride(from: 31, through: 0, by: -1) {
        var d = Int(p256Order[i]) - Int(s[i]) - borrow
        borrow = d < 0 ? 1 : 0
        if d < 0 { d += 256 }
        out[i] = UInt8(d)
    }
    return out
}

func hexBytes(_ hex: String) -> [UInt8] {
    var out: [UInt8] = []
    var it = hex.utf8.makeIterator()
    while let a = it.next(), let b = it.next() {
        func v(_ c: UInt8) -> UInt8 { c <= 0x39 ? c - 0x30 : (c | 0x20) - 0x57 }
        out.append(v(a) << 4 | v(b))
    }
    return out
}

/// A precomputed digest handed to swift-crypto's ECDSA, as Java's NONEwithECDSA takes one.
struct RawDigest: Digest {
    static var byteCount: Int { 32 }
    let bytes: [UInt8]
    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R { try bytes.withUnsafeBytes(body) }
    func makeIterator() -> Array<UInt8>.Iterator { bytes.makeIterator() }
    var description: String { "RawDigest" }
}

private let PKCS8_HEADER = "-----BEGIN PRIVATE KEY-----"
private let PKCS8_FOOTER = "-----END PRIVATE KEY-----"
private let SEC1_HEADER = "-----BEGIN EC PRIVATE KEY-----"
private let SEC1_FOOTER = "-----END EC PRIVATE KEY-----"
private let ENCRYPTED_HEADER = "-----BEGIN ENCRYPTED PRIVATE KEY-----"

/// The EC private key in a PKCS#8 or SEC1 PEM.
public func readPrivateKeyPem(_ pem: [UInt8]) throws -> OwnerKey {
    // String(pem, US_ASCII): a byte above 0x7F becomes U+FFFD, which is neither a marker nor whitespace.
    let text = pem.map { $0 < 0x80 ? $0 : 0x3F }
    if contains(text, ENCRYPTED_HEADER) { throw CredentialsError("the owner key is encrypted") }
    if contains(text, SEC1_HEADER) {
        return try OwnerKey(scalar: sec1Scalar(try derBody(text, SEC1_HEADER, SEC1_FOOTER)))
    }
    if contains(text, PKCS8_HEADER) {
        let der = try derBody(text, PKCS8_HEADER, PKCS8_FOOTER)
        guard let (curve, scalar) = try? JavaKeyRead.pkcs8EC(der) else {
            // An RSA key in a PKCS#8 PEM fails here.
            throw CredentialsError("the owner key is not an elliptic curve key")
        }
        guard curve == p256Oid else { throw CredentialsError("the owner key is not a P-256 key") }
        return try OwnerKey(scalar: scalar)
    }
    throw CredentialsError("this is not a PEM private key")
}

private func indexOf(_ text: [UInt8], _ needle: String, from: Int = 0) -> Int? {
    let n = Array(needle.utf8)
    guard text.count >= n.count, from <= text.count - n.count else { return nil }
    for i in from...(text.count - n.count) where text[i] == n[0] && Array(text[i..<(i + n.count)]) == n { return i }
    return nil
}

private func contains(_ text: [UInt8], _ needle: String) -> Bool { indexOf(text, needle) != nil }

/// Kotlin Char.isWhitespace for an ASCII character.
private func isKotlinWhitespace(_ c: UInt8) -> Bool { (0x09...0x0D).contains(c) || (0x1C...0x20).contains(c) }

/// The base64 between a PEM's two markers, decoded.
private func derBody(_ text: [UInt8], _ header: String, _ footer: String) throws -> [UInt8] {
    let start = indexOf(text, header)! + header.utf8.count
    guard let end = indexOf(text, footer, from: start) else { throw CredentialsError("this is not a PEM private key") }
    let body = text[start..<end].filter { !isKotlinWhitespace($0) }
    guard let der = javaBase64Decode(Array(body)) else { throw CredentialsError("this is not a PEM private key") }
    return der
}

/// The private scalar out of a SEC1 `ECPrivateKey`, RFC 5915 section 3.
private func sec1Scalar(_ der: [UInt8]) throws -> [UInt8] {
    do {
        var outer = DerReader(der)
        var sequence = DerReader(try outer.read(DerReader.SEQUENCE))
        _ = try sequence.read(DerReader.INTEGER)
        let scalar = try sequence.read(DerReader.OCTET_STRING)
        if scalar.count > 32 { throw CredentialsError("the owner key is not a P-256 key") }
        return [UInt8](repeating: 0, count: 32 - scalar.count) + scalar
    } catch is DerReader.Failure {
        throw CredentialsError("the owner key is not in the expected format")
    }
}

// MARK: - java.util.Base64

private let base64Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
private let base64Values: [Int8] = {
    var t = [Int8](repeating: -1, count: 256)
    for (i, c) in base64Alphabet.enumerated() { t[Int(c)] = Int8(i) }
    t[Int(UInt8(ascii: "="))] = -2
    return t
}()

/// `Base64.getDecoder().decode`: the basic alphabet, padding optional, trailing bits not checked.
public func javaBase64Decode(_ src: [UInt8]) -> [UInt8]? {
    var out: [UInt8] = []
    var bits = 0, shiftto = 18, sp = 0
    let sl = src.count
    while sp < sl {
        let v = base64Values[Int(src[sp])]
        sp += 1
        if v < 0 {
            guard v == -2 else { return nil }
            if shiftto == 6 && (sp == sl || src[sp] != UInt8(ascii: "=")) || shiftto == 18 { return nil }
            if shiftto == 6 { sp += 1 }
            break
        }
        bits |= Int(v) << shiftto
        shiftto -= 6
        if shiftto < 0 {
            out += [UInt8(bits >> 16 & 0xFF), UInt8(bits >> 8 & 0xFF), UInt8(bits & 0xFF)]
            shiftto = 18
            bits = 0
        }
    }
    if shiftto == 6 { out.append(UInt8(bits >> 16 & 0xFF)) }
    else if shiftto == 0 { out += [UInt8(bits >> 16 & 0xFF), UInt8(bits >> 8 & 0xFF)] }
    else if shiftto == 12 { return nil }
    if sp < sl { return nil }
    return out
}

/// `Base64.getEncoder().encodeToString`.
public func javaBase64Encode(_ data: [UInt8]) -> String {
    var out: [UInt8] = []
    var i = 0
    while i + 3 <= data.count {
        let n = Int(data[i]) << 16 | Int(data[i + 1]) << 8 | Int(data[i + 2])
        out += [base64Alphabet[n >> 18 & 63], base64Alphabet[n >> 12 & 63], base64Alphabet[n >> 6 & 63], base64Alphabet[n & 63]]
        i += 3
    }
    let rest = data.count - i
    if rest == 1 {
        let n = Int(data[i]) << 16
        out += [base64Alphabet[n >> 18 & 63], base64Alphabet[n >> 12 & 63], 0x3D, 0x3D]
    } else if rest == 2 {
        let n = Int(data[i]) << 16 | Int(data[i + 1]) << 8
        out += [base64Alphabet[n >> 18 & 63], base64Alphabet[n >> 12 & 63], base64Alphabet[n >> 6 & 63], 0x3D]
    }
    return String(decoding: out, as: UTF8.self)
}
