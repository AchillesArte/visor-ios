import Crypto

/// Ported from core/identity ConstellationManifest.kt: the glasses' constellation manifest, the peers they trust,
/// signed by an authority key the phone installs. Layout: ConstellationSignedContent {1 signature, 2 0, 3 body};
/// body {1 version, 2 a 4-byte key salt, 3 the content key wrapped for each device and then each app, 4 a public key,
/// 5 the device list, sealed with a key derived from the content key, 6 the app list, sealed with the content key}.
/// Every wrap is made with the authority key, which the glasses learned from SetManifestAuthorityKey.
public enum ConstellationManifest {
    /// svc10, the link manager, carries the install.
    public static let SERVICE = 10
    public static let GET_VERSION = 4144
    public static let VERSION_INFO = 4145
    public static let SET_AUTHORITY_KEY = 4127
    public static let FILE_DATA = 4122
    public static let FILE_COMPLETE = 4126
    private static let CHUNK = 1024

    /// A device: its receipt key (64 raw bytes), vendor data (see [vendorData]) and Bluetooth addresses.
    public struct Device {
        public let publicKey: [UInt8], vendorData: [UInt8], btcAddress: String, bleAddress: String
        public init(publicKey: [UInt8], vendorData: [UInt8], btcAddress: String, bleAddress: String) {
            self.publicKey = publicKey; self.vendorData = vendorData; self.btcAddress = btcAddress; self.bleAddress = bleAddress
        }
    }

    /// An app: its key and its package, which the glasses name its link's App scope by.
    public struct App {
        public let publicKey: [UInt8], bundleId: String
        public init(publicKey: [UInt8], bundleId: String) { self.publicKey = publicKey; self.bundleId = bundleId }
    }

    /// The manifest the glasses hold: GET_VERSION's answer {1 version, 2 key salt}.
    public struct Version: Equatable { public let version: Int64; public let salt: [UInt8] }

    public static func version(_ payload: [UInt8]) throws -> Version {
        let f = try Wire.parse(payload)
        return Version(version: f.varint(1), salt: f.bytes(2))
    }

    /// Vendor data as the Meta app writes it: 0x01 0xAB, then the product id, big endian.
    public static func vendorData(_ product: Int32) -> [UInt8] {
        [1, 0xAB, UInt8(truncatingIfNeeded: product >> 8), UInt8(truncatingIfNeeded: product)]
    }

    /// SHA256(SHA256(key) ‖ salt): a peer's tag. A key wrap keeps 10 bytes of it, an EnableTrust 8.
    public static func keyTag(_ publicKey: [UInt8], _ salt: [UInt8]) -> [UInt8] { SHA256.hash(SHA256.hash(publicKey) + salt) }

    public struct ManifestError: Error, Equatable, CustomStringConvertible { public let description: String }

    /// The signed manifest for [devices] and [apps], at [version], with a fresh salt and content key from [randomBytes]
    /// (drawn in the Kotlin's order: salt 4, content key 32, an IV of 16 per wrap, the device-list IV, the app-list IV).
    /// The signature is ECDSA and so differs on every call; every other byte is fixed by the inputs and the randomness.
    public static func build(authority: OwnerKey, authorityPublic: [UInt8], devices: [Device], apps: [App], version: Int64,
                             groupId: [UInt8], randomBytes: (Int) -> [UInt8] = secureRandomBytes) throws -> [UInt8] {
        guard !devices.isEmpty else { throw ManifestError(description: "a manifest needs the glasses among its devices") }
        let salt = randomBytes(4)
        let contentKey = randomBytes(32)
        let listKey = hkdf(contentKey, sha(contentKey, sha(contentKey)))
        let agreement = try P256.KeyAgreement.PrivateKey(rawRepresentation: authority.signing.rawRepresentation)

        func wrap(_ publicKey: [UInt8]) throws -> [UInt8] {
            let key = hkdf(try Ecdh.computeSharedSecret(agreement, peerPublic64: publicKey), sha(salt))
            let iv = randomBytes(16)
            return try Wire.fieldBytes(1, iv) + Wire.fieldBytes(2, try aes(key, iv, contentKey)) +
                Wire.fieldBytes(3, Array(keyTag(publicKey, salt).prefix(10)))
        }
        func sealed(_ key: [UInt8], _ list: [UInt8]) throws -> [UInt8] {
            let iv = randomBytes(16)
            return try Wire.fieldBytes(1, iv) + Wire.fieldBytes(2, try aes(key, iv, pad(list)))
        }

        var deviceList: [UInt8] = []
        for d in devices {
            var entry = try Wire.fieldBytes(1, try publicKeyMessage(d.publicKey)) + Wire.fieldBytes(2, d.vendorData)
            if !d.btcAddress.isEmpty { entry += try Wire.fieldString(4, d.btcAddress) }
            entry += try Wire.fieldString(5, d.bleAddress)
            deviceList += try Wire.fieldBytes(1, entry)
        }
        deviceList += try Wire.fieldBytes(2, groupId)
        var appList: [UInt8] = []
        for a in apps {
            appList += try Wire.fieldBytes(1, try Wire.fieldBytes(1, try publicKeyMessage(a.publicKey)) + Wire.fieldString(3, a.bundleId))
        }

        var body = try Wire.fieldVarint(1, version) + Wire.fieldBytes(2, salt)
        for key in devices.map(\.publicKey) + apps.map(\.publicKey) { body += try Wire.fieldBytes(3, try wrap(key)) }
        body += try Wire.fieldBytes(4, try publicKeyMessage(authorityPublic))
        body += try Wire.fieldBytes(5, try sealed(listKey, deviceList))
        if !apps.isEmpty { body += try Wire.fieldBytes(6, try sealed(contentKey, appList)) }
        return try Wire.fieldBytes(1, try authority.signDigest(sha(body))) + Wire.fieldVarint(2, 0) + Wire.fieldBytes(3, body)
    }

    /// SetManifestAuthorityKey {1 the authority's 64-byte public key}. Installing it clears the glasses' manifest.
    public static func authorityKey(_ publicKey: [UInt8]) throws -> [UInt8] { try Wire.fieldBytes(1, publicKey) }

    /// The manifest in 1024-byte pieces, each with its message type: data, and the last one complete.
    public static func chunks(_ manifest: [UInt8]) -> [(type: Int, piece: [UInt8])] {
        let pieces = stride(from: 0, to: manifest.count, by: CHUNK).map { Array(manifest[$0..<min(manifest.count, $0 + CHUNK)]) }
        return pieces.enumerated().map { (i, p) in (i == pieces.count - 1 ? FILE_COMPLETE : FILE_DATA, p) }
    }

    // ConstellationManifest.PublicKey {1 key, 2 curve: secp256r1 is 0}.
    private static func publicKeyMessage(_ raw: [UInt8]) throws -> [UInt8] { try Wire.fieldBytes(1, raw) + Wire.fieldVarint(2, 0) }

    // AirShield's padding: PKCS#7 lengths with the top two bits of each pad byte set.
    static func pad(_ data: [UInt8]) -> [UInt8] {
        let n = 16 - data.count % 16
        return data + [UInt8](repeating: UInt8(n | 0xC0), count: n)
    }

    private static func aes(_ key: [UInt8], _ iv: [UInt8], _ data: [UInt8]) throws -> [UInt8] {
        try AirShieldCipher.aesCbc(key: key, iv: iv, data: data, encrypt: true)
    }

    // HKDF-SHA256 to 32 bytes with AirShield's info, which its HKDF puts in when the caller gives none.
    private static func hkdf(_ ikm: [UInt8], _ salt: [UInt8]) -> [UInt8] {
        let prk = SHA256.hmac(key: salt, data: ikm)
        return SHA256.hmac(key: prk, data: Array("AirShield".utf8) + [1])
    }

    private static func sha(_ parts: [UInt8]...) -> [UInt8] { SHA256.hash(parts.flatMap { $0 }) }
}
