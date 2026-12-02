/// Verifying the glasses, not only being verified by them.
///
/// New on Windows; the Kotlin original acknowledges the glasses' trust pushes without checking them.
/// Derived from three live sessions with RB Meta glasses (Dec 1 2026, docs/STATE.md "Live peer trust"):
/// the service 79 push carries a P-256 signature, r then s, over the mirror of our own channel binding,
/// `SHA256(SHA256(myChallenge ‖ myPub) ‖ SHA256(glassesSeed ‖ glassesEnablePub))`. The signing key is static
/// for a pair of glasses, and SHA256 of its raw 64-byte form is field 1 of the glasses' service 30 message.
public struct PeerBinding: Equatable {
    /// Our RequestEncryption challenge (16 bytes).
    public let myChallenge: [UInt8]
    /// Our ephemeral public key, 64 bytes `x ‖ y`.
    public let myPub: [UInt8]
    /// The glasses' EnableEncryption seed (32 bytes).
    public let glSeed: [UInt8]
    /// The glasses' EnableEncryption public key, 64 bytes `x ‖ y`.
    public let glEnablePub: [UInt8]

    public init(myChallenge: [UInt8], myPub: [UInt8], glSeed: [UInt8], glEnablePub: [UInt8]) {
        self.myChallenge = myChallenge; self.myPub = myPub; self.glSeed = glSeed; self.glEnablePub = glEnablePub
    }

    /// The digest the glasses sign for us: the mirror of [HandshakeBinding.txChallenge].
    public func rxChallenge() -> [UInt8] {
        SHA256.hash(SHA256.hash(myChallenge + myPub) + SHA256.hash(glSeed + glEnablePub))
    }
}

/// The glasses' service 79 trust push (message type 1): an 8-byte key hint, a 64-byte signature, a version.
public struct GlassesTrustClaim: Equatable {
    public let hint: [UInt8]
    public let signature: [UInt8]
    public let version: Int64

    /// Parse the message body (after the DataX header). Trailing cipher padding after the last field is ignored.
    public static func parse(_ body: [UInt8]) throws -> GlassesTrustClaim {
        var hint: [UInt8]?, sig: [UInt8]?, version: Int64 = 0
        var o = 0
        func varint() throws -> UInt64 {
            var r: UInt64 = 0, s: UInt64 = 0
            while true {
                guard o < body.count, s < 64 else { throw ProtocolError.invalidArgument("trust claim: truncated varint") }
                let c = body[o]; o += 1
                r |= UInt64(c & 0x7f) << s; s += 7
                if c < 0x80 { return r }
            }
        }
        while o < body.count, hint == nil || sig == nil || version == 0 {
            let key = body[o]
            switch key {
            case 0x0a, 0x12:
                o += 1
                let n = Int(try varint())
                guard n >= 0, o + n <= body.count else { throw ProtocolError.invalidArgument("trust claim: field overruns body") }
                if key == 0x0a { hint = Array(body[o..<o + n]) } else { sig = Array(body[o..<o + n]) }
                o += n
            case 0x18:
                o += 1; version = Int64(bitPattern: try varint())
            default:
                o = body.count
            }
        }
        guard let h = hint, let s = sig, s.count == 64 else {
            throw ProtocolError.invalidArgument("trust claim: needs a hint and a 64-byte signature")
        }
        return GlassesTrustClaim(hint: h, signature: s, version: version)
    }
}

public enum PeerTrust {
    /// SHA256 of the raw 64-byte key: the key ID the glasses send as field 1 of service 30.
    public static func keyId(_ publicKey64: [UInt8]) -> [UInt8] { SHA256.hash(publicKey64) }

    /// True when [signature] (r ‖ s, 64 bytes) is a valid P-256 ECDSA signature by [publicKey64] over [digest] as given.
    public static func verify(signature: [UInt8], digest: [UInt8], publicKey64: [UInt8]) -> Bool {
        guard signature.count == 64, digest.count == 32, publicKey64.count == 64 else { return false }
        return p256VerifyDigest(signature: signature, digest: digest, publicKey64: publicKey64)
    }

    /// Check a service 79 push against a pinned glasses key for this session's binding.
    public static func verify(claim: GlassesTrustClaim, binding: PeerBinding, pinnedKey64: [UInt8]) -> Bool {
        verify(signature: claim.signature, digest: binding.rxChallenge(), publicKey64: pinnedKey64)
    }
}
