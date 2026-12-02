import Foundation

/// Link-setup messages. Ported from core/protocol/Messages.kt.
/// Kotlin `Int` fields keep their 32-bit truncation on decode; `Long` fields are `Int64`.

@inline(__always) private func int32(_ v: Int64) -> Int { Int(Int32(truncatingIfNeeded: v)) }

/// First handshake message: the initiator proposes ECDH parameters.
public struct RequestEncryption: Equatable {
    public var publicKey: [UInt8]
    public var challenge: [UInt8]
    public var ellipticCurve: Int
    public var supportedParameters: Int
    public var keyHint: [[UInt8]]
    public var quirks: Int
    public var airshieldVersion: Int
    /// Whether field 4 was on the wire.
    public var hasSupportedParameters: Bool

    public init(publicKey: [UInt8], challenge: [UInt8], ellipticCurve: Int = 0, supportedParameters: Int,
                keyHint: [[UInt8]] = [], quirks: Int = 0, airshieldVersion: Int = 16,
                hasSupportedParameters: Bool = true) {
        self.publicKey = publicKey; self.challenge = challenge; self.ellipticCurve = ellipticCurve
        self.supportedParameters = supportedParameters; self.keyHint = keyHint; self.quirks = quirks
        self.airshieldVersion = airshieldVersion; self.hasSupportedParameters = hasSupportedParameters
    }

    /// Throws `invalidArgument` for a negative curve, parameters or version, as Kotlin's `require` does.
    public func encode() throws -> [UInt8] {
        var parts = try Wire.fieldBytes(1, publicKey)
        parts += try Wire.fieldBytes(2, challenge)
        parts += try Wire.fieldVarint(3, Int64(ellipticCurve))
        parts += try Wire.fieldVarint(4, Int64(supportedParameters))
        for hint in keyHint { parts += try Wire.fieldBytes(5, hint) }
        parts += try Wire.fieldVarintNonZero(6, Int64(quirks))
        parts += try Wire.fieldVarint(7, Int64(airshieldVersion))
        return parts
    }

    public static func decode(_ data: [UInt8]) throws -> RequestEncryption {
        let f = try Wire.parse(data)
        return RequestEncryption(
            publicKey: f.bytes(1), challenge: f.bytes(2), ellipticCurve: int32(f.varint(3)),
            supportedParameters: int32(f.varint(4)), keyHint: f.repeatedBytes(5), quirks: int32(f.varint(6)),
            airshieldVersion: int32(f.varint(7)), hasSupportedParameters: f.has(4))
    }
}

/// Second handshake message: the responder accepts and provides the seed and IV.
public struct EnableEncryption: Equatable {
    public var publicKey: [UInt8]
    public var seed: [UInt8]
    public var iv: [UInt8]
    /// The sender's preamble seq, unsigned 32-bit.
    public var base: Int64
    public var parameters: Int
    public var quirks: Int
    public var phasedLinkSetupSupported: Int
    public var supportedLinkSetupServices: Int64
    public var linkSwitchVersionSupported: Int
    /// Whether field 5 was on the wire.
    public var hasParameters: Bool

    public init(publicKey: [UInt8], seed: [UInt8], iv: [UInt8], base: Int64 = 0, parameters: Int, quirks: Int = 0,
                phasedLinkSetupSupported: Int = 0, supportedLinkSetupServices: Int64 = 0,
                linkSwitchVersionSupported: Int = 0, hasParameters: Bool = true) {
        self.publicKey = publicKey; self.seed = seed; self.iv = iv; self.base = base; self.parameters = parameters
        self.quirks = quirks; self.phasedLinkSetupSupported = phasedLinkSetupSupported
        self.supportedLinkSetupServices = supportedLinkSetupServices
        self.linkSwitchVersionSupported = linkSwitchVersionSupported; self.hasParameters = hasParameters
    }

    /// Fields 1 to 5 always; 6 to 9 only when non-zero.
    public func encode() throws -> [UInt8] {
        var parts = try Wire.fieldBytes(1, publicKey)
        parts += try Wire.fieldBytes(2, seed)
        parts += try Wire.fieldBytes(3, iv)
        parts += try Wire.fieldVarint(4, base)
        parts += try Wire.fieldVarint(5, Int64(parameters))
        parts += try Wire.fieldVarintNonZero(6, Int64(quirks))
        parts += try Wire.fieldVarintNonZero(7, Int64(phasedLinkSetupSupported))
        parts += try Wire.fieldVarintNonZero(8, supportedLinkSetupServices)
        parts += try Wire.fieldVarintNonZero(9, Int64(linkSwitchVersionSupported))
        return parts
    }

    public static func decode(_ data: [UInt8]) throws -> EnableEncryption {
        let f = try Wire.parse(data)
        let has = f.has(5)
        return EnableEncryption(
            publicKey: f.bytes(1), seed: f.bytes(2), iv: f.bytes(3), base: f.varint(4),
            // Left out, the glasses mean 31: Multikey on.
            parameters: has ? int32(f.varint(5)) : 31,
            quirks: int32(f.varint(6)), phasedLinkSetupSupported: int32(f.varint(7)),
            supportedLinkSetupServices: f.varint(8), linkSwitchVersionSupported: int32(f.varint(9)),
            hasParameters: has)
    }
}

/// Final handshake message: {1 state, 2 the sender's stream uuid, 3 the sender's link uuid}.
public enum EndLinkSetup {
    public static let ready = 0
    public static let main = 1

    public static func encode(state: Int, streamUuid: [UInt8], linkUuid: [UInt8]) throws -> [UInt8] {
        // The glasses drop the channel silently on a non-v4 uuid.
        guard LinkUuid.isValid(streamUuid) && LinkUuid.isValid(linkUuid) else {
            throw ProtocolError.invalidArgument("EndLinkSetup uuids must be RFC 4122 v4")
        }
        return try Wire.fieldVarint(1, Int64(state)) + Wire.fieldBytes(2, streamUuid) + Wire.fieldBytes(3, linkUuid)
    }

    /// The link uuid in a peer's EndLinkSetup, which its switch messages name this link by.
    public static func linkUuid(_ payload: [UInt8]) -> [UInt8]? {
        guard let b = try? Wire.parse(payload).bytes(3), b.count == 16 else { return nil }
        return b
    }
}

/// svc10 switch messages, {1 target}.
public enum LinkSwitch {
    public static let service = 10
    public static let switchLink = 4117
    public static let switchTransportLink = 4128
    /// GET_MANIFEST_VERSION, which the glasses always answer: a cheap sign of life.
    public static let getManifestVersion = 4144

    public static func encode(target: [UInt8]) throws -> [UInt8] { try Wire.fieldBytes(1, target) }

    public static func target(_ payload: [UInt8]) -> [UInt8]? { try? Wire.parse(payload).bytes(1) }
}

/// The 16-byte UUIDs EndLinkSetup carries, and the firmware check they have to pass.
public enum LinkUuid {
    /// 16 bytes of a random (version 4, variant 10xx) UUID.
    public static func random() -> [UInt8] {
        let u = UUID().uuid
        return [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
    }

    public static func isValid(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && (bytes[6] & 0xF0) == 0x40 && (bytes[8] & 0xC0) == 0x80
    }
}

/// 16 bytes as a dashed lowercase uuid; any other length as hex.
public func uuidText(_ raw: [UInt8]) -> String {
    guard raw.count == 16 else { return Thrift.hex(raw) }
    let u: uuid_t = (raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
                     raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15])
    return UUID(uuid: u).uuidString.lowercased()
}
