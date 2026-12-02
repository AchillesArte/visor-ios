import Foundation

/// AirShield key schedule. Ported from core/protocol/Kdf.kt (byte-for-byte).
public struct SessionKeys: Equatable {
    public let aesKey: [UInt8]
    public let hmacKey: [UInt8]
    public let iv: [UInt8]
}

public enum Kdf {
    static let airshieldInfo = Array("AirShield".utf8)
    static let hmacDeriveLabel = Array("hmac_derive".utf8)
    public static let multikeyFlag = 4
    public static let quirksQcs7 = 1

    static var qcs7Info: [UInt8] {
        var info = airshieldInfo
        if info.count < 128 { info += [UInt8](repeating: 0, count: 128 - info.count) } else { info = Array(info.prefix(128)) }
        return info + [32,0,0,0,0,1,0,0]
    }

    public static func deriveDirectionKeys(ecdhSecret: [UInt8], nonce: [UInt8], seed: [UInt8],
                                           preambleIv: [UInt8], multikey: Bool = true, quirks: Int = 0) -> SessionKeys {
        precondition(ecdhSecret.count == 32, "ECDH secret must be 32 bytes")
        precondition(preambleIv.count == 16, "preamble IV must be 16 bytes")
        let info = quirks == quirksQcs7 ? qcs7Info : airshieldInfo
        let aesKey = expand(extract(salt: sha(nonce, seed), ikm: ecdhSecret), info: info)
        if !multikey { return SessionKeys(aesKey: aesKey, hmacKey: aesKey, iv: preambleIv) }
        let hmacKey = expand(extract(salt: sha(seed, nonce, hmacDeriveLabel), ikm: ecdhSecret), info: info)
        return SessionKeys(aesKey: aesKey, hmacKey: hmacKey, iv: preambleIv)
    }

    static func sha(_ parts: [UInt8]...) -> [UInt8] { SHA256.hash(parts.flatMap { $0 }) }
    static func extract(salt: [UInt8], ikm: [UInt8]) -> [UInt8] { SHA256.hmac(key: salt, data: ikm) }
    static func expand(_ prk: [UInt8], info: [UInt8]) -> [UInt8] { SHA256.hmac(key: prk, data: info + [1]) }
}
