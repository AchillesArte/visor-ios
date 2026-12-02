import Crypto
import _CryptoExtras
import Foundation

/// Raised when a frame's MAC or length does not verify.
public struct AuthenticationError: Error, Equatable { public let message: String }

/// AirShield per-frame cipher: AES-256-CBC + truncated HMAC-SHA256, encrypt-then-MAC.
/// Ported from core/protocol/Cipher.kt (byte-for-byte; JDK-checked vectors).
public enum AirShieldCipher {
    public static let tagSize = 8
    public static let block = 16
    /// Modified PKCS#7: the pad byte is pad_len + 0xC0.
    public static let padOffset = 0xC0
    public static let counterPrefix: UInt32 = 0x0000_0202

    public static func pad(_ data: [UInt8]) -> [UInt8] {
        let padLen = block - (data.count % block)
        return data + [UInt8](repeating: UInt8((padLen + padOffset) & 0xFF), count: padLen)
    }

    public static func stripPad(_ data: [UInt8]) -> [UInt8] {
        guard let lastByte = data.last else { return data }
        let last = Int(lastByte)
        let padLen = (last - padOffset) & 0xFF
        if !(1...block).contains(padLen) || padLen > data.count { return data }
        for i in (data.count - padLen)..<data.count where Int(data[i]) != last { return data }
        return Array(data[0..<(data.count - padLen)])
    }

    static func aesCbc(key: [UInt8], iv: [UInt8], data: [UInt8], encrypt: Bool) throws -> [UInt8] {
        let k = SymmetricKey(data: key)
        let ivv = try AES._CBC.IV(ivBytes: iv)
        let out = encrypt ? try AES._CBC.encrypt(data, using: k, iv: ivv, noPadding: true)
                          : try AES._CBC.decrypt(data, using: k, iv: ivv, noPadding: true)
        return Array(out)
    }

    static func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)] }
}

/// One direction's crypto on AirShield DATA frame bodies: seal for tx, unseal for rx.
public final class FrameCrypto {
    private let aesKey: [UInt8]
    private let hmacKey: [UInt8]
    private var iv: [UInt8]
    public private(set) var seq: UInt32
    private let macPrefix: [UInt8]

    public init(keys: SessionKeys, initSeq: UInt32 = 0, quirks: Int = 0) throws {
        guard keys.aesKey.count == 32, keys.hmacKey.count == 32, keys.iv.count == AirShieldCipher.block else {
            throw VisorCryptoError.badLength("bad key/iv sizes for AES-256-CBC + HMAC-SHA256")
        }
        aesKey = keys.aesKey; hmacKey = keys.hmacKey; iv = keys.iv; seq = initSeq
        macPrefix = AirShieldCipher.le32(AirShieldCipher.counterPrefix | (UInt32(quirks & 0xFF) << 24))
    }

    private func mac(_ blockCount: Int, _ ciphertext: [UInt8]) -> [UInt8] {
        let input = macPrefix + AirShieldCipher.le32(seq) + [UInt8(blockCount)] + ciphertext
        return Array(SHA256.hmac(key: hmacKey, data: input).prefix(AirShieldCipher.tagSize))
    }

    public func seal(_ plaintext: [UInt8]) throws -> [UInt8] {
        let ct = try AirShieldCipher.aesCbc(key: aesKey, iv: iv, data: AirShieldCipher.pad(plaintext), encrypt: true)
        let blockCount = ct.count / AirShieldCipher.block - 1
        guard (0...0xFF).contains(blockCount) else {
            throw VisorCryptoError.badLength("plaintext too large for a single AirShield frame")
        }
        let frame = mac(blockCount, ct) + [UInt8(blockCount)] + ct
        iv = Array(ct.suffix(AirShieldCipher.block))
        seq &+= 1
        return frame
    }

    /// Verify and decrypt one DATA frame body. The pad stays (DataX strips it with stripPad).
    public func unseal(_ frame: [UInt8]) throws -> [UInt8] {
        let t = AirShieldCipher.tagSize, b = AirShieldCipher.block
        guard frame.count >= t + 1 + b else { throw AuthenticationError(message: "frame too short") }
        let tag = Array(frame[0..<t])
        let blockCount = Int(frame[t])
        let ct = Array(frame[(t + 1)...])
        guard ct.count == (blockCount + 1) * b else {
            throw AuthenticationError(message: "ciphertext length does not match the block count")
        }
        var diff: UInt8 = 0
        for (x, y) in zip(tag, mac(blockCount, ct)) { diff |= x ^ y }
        guard diff == 0 else { throw AuthenticationError(message: "MAC verification failed") }
        let pt = try AirShieldCipher.aesCbc(key: aesKey, iv: iv, data: ct, encrypt: false)
        iv = Array(ct.suffix(b))
        seq &+= 1
        return pt
    }
}
