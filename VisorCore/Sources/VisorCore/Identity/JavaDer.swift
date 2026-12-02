/// The parts of the JDK's DER, X.509, SubjectPublicKeyInfo and PKCS#8 readers that decide what the Kotlin identity
/// code accepts: `CertificateFactory("X.509")`, `KeyFactory("EC")` with `X509EncodedKeySpec` and `PKCS8EncodedKeySpec`.
/// Behaviour is taken from OpenJDK 25 (sun.security.util.DerValue/DerInputStream, sun.security.x509.X509CertImpl,
/// X509CertInfo, X500Name, CertificateValidity, AlgorithmId, X509Key, sun.security.pkcs.PKCS8Key,
/// sun.security.ec.ECPublicKeyImpl/ECPrivateKeyImpl/ECUtil) and checked against vectors from the real Kotlin.
/// Java checks structure strictly but not content: a public point is never checked to lie on its curve.

struct JavaDerError: Error { let why: String }

/// One DER value. Lengths are read as the JDK reads them: short or long form, non-minimal long forms allowed,
/// at most four length bytes, no indefinite form.
struct JDerValue {
    let tag: UInt8
    let content: [UInt8]
    var isConstructed: Bool { tag & 0x20 != 0 }
    func isContextSpecific(_ n: UInt8) -> Bool { tag & 0xC0 == 0x80 && tag & 0x1F == n }
}

struct JDerStream {
    private let data: [UInt8]
    private(set) var at: Int
    private let end: Int

    init(_ data: [UInt8]) { self.data = data; at = 0; end = data.count }
    init(_ data: [UInt8], from: Int, to: Int) { self.data = data; at = from; end = to }

    var available: Int { end - at }

    mutating func byte() throws -> UInt8 {
        guard at < end else { throw JavaDerError(why: "short read") }
        defer { at += 1 }
        return data[at]
    }

    mutating func length() throws -> Int {
        let first = try byte()
        if first < 0x80 { return Int(first) }
        let n = Int(first & 0x7F)
        if n == 0 { throw JavaDerError(why: "indefinite length") }
        if n > 4 { throw JavaDerError(why: "too much data") }
        var value = 0
        for _ in 0..<n { value = value << 8 | Int(try byte()) }
        if value > Int(Int32.max) { throw JavaDerError(why: "negative length") }
        return value
    }

    mutating func value() throws -> JDerValue {
        let tag = try byte()
        if tag & 0x1F == 0x1F { throw JavaDerError(why: "multi-byte tag") }
        let n = try length()
        guard n <= available else { throw JavaDerError(why: "short read") }
        defer { at += n }
        return JDerValue(tag: tag, content: Array(data[at..<(at + n)]))
    }

    /// The values inside a SEQUENCE or SET [tag], which must fill it exactly.
    mutating func elements(_ tag: UInt8) throws -> [JDerValue] {
        let v = try value()
        guard v.tag == tag else { throw JavaDerError(why: "tag error") }
        return try v.elements()
    }
}

extension JDerValue {
    var stream: JDerStream { JDerStream(content) }

    func elements() throws -> [JDerValue] {
        var s = stream
        var out: [JDerValue] = []
        while s.available > 0 { out.append(try s.value()) }
        return out
    }

    /// DerValue.getBigInteger's checks, then the value as an Int when it fits 32 bits (getInteger).
    func integer() throws -> Int {
        guard tag == 0x02 else { throw JavaDerError(why: "not an integer") }
        try JDerValue.checkInteger(content)
        // BigInteger(content), then the Int range: redundant sign bytes are allowed (OpenJDK 25 reads 02 02 00 00 as 0).
        let negative = content[0] & 0x80 != 0
        var c = content[...]
        while c.count > 1, c.first == (negative ? 0xFF : 0x00), (c[c.startIndex + 1] & 0x80 != 0) == negative { c = c.dropFirst() }
        guard c.count <= 4 else { throw JavaDerError(why: "integer exceeds 32 bits") }
        var v = negative ? -1 : 0
        for b in c { v = v << 8 | Int(b) }
        guard v >= Int(Int32.min) && v <= Int(Int32.max) else { throw JavaDerError(why: "integer exceeds 32 bits") }
        return v
    }

    static func checkInteger(_ c: [UInt8]) throws {
        // Only an empty INTEGER is refused; redundant leading 00 or FF bytes pass (Identity2Vectors: version 00 02).
        if c.isEmpty { throw JavaDerError(why: "zero length integer") }
    }

    func octetString() throws -> [UInt8] {
        guard tag == 0x04 else { throw JavaDerError(why: "not an octet string") }
        return content
    }

    /// getUnalignedBitString: the pad count, then the bits; the pad bits come back cleared.
    func unalignedBitString(implicit: Bool = false) throws -> (bits: [UInt8], pad: Int) {
        guard implicit || tag == 0x03 else { throw JavaDerError(why: "not a bit string") }
        guard let pad = content.first else { throw JavaDerError(why: "zero length bit string") }
        guard pad <= 7 else { throw JavaDerError(why: "invalid number of padding bits") }
        var bits = Array(content.dropFirst())
        if bits.isEmpty && pad != 0 { throw JavaDerError(why: "invalid padding") }
        if pad != 0 { bits[bits.count - 1] &= UInt8(0xFF << pad & 0xFF) }
        return (bits, Int(pad))
    }

    /// ObjectIdentifier's encoding checks; the result is the OID's content bytes.
    func oid() throws -> [UInt8] {
        guard tag == 0x06 else { throw JavaDerError(why: "not an OID") }
        guard let last = content.last, last & 0x80 == 0 else { throw JavaDerError(why: "OID not ended") }
        for i in content.indices where content[i] == 0x80 && (i == 0 || content[i - 1] & 0x80 == 0) {
            throw JavaDerError(why: "useless extra octet")
        }
        return content
    }
}

/// AlgorithmId.parse: an OID and at most one parameter; an empty NULL counts as no parameter.
struct JAlgorithmId: Equatable {
    let oid: [UInt8]
    let params: JDerValueBytes?

    init(_ v: JDerValue) throws {
        guard v.tag == 0x30 else { throw JavaDerError(why: "algid parse error, not a sequence") }
        var s = v.stream
        oid = try s.value().oid()
        var p: JDerValueBytes? = nil
        if s.available > 0 {
            let value = try s.value()
            if value.tag == 0x05 {
                if !value.content.isEmpty { throw JavaDerError(why: "invalid NULL") }
            } else {
                p = JDerValueBytes(tag: value.tag, content: value.content)
            }
            if s.available > 0 { throw JavaDerError(why: "extra data") }
        }
        params = p
    }
}

struct JDerValueBytes: Equatable { let tag: UInt8; let content: [UInt8] }

/// The named curves the JDK's CurveDB knows, by OID content bytes, with their field size in bytes.
/// Only curves whose coordinates fit 32 bytes are listed: a larger one fails `to32` and so reads as no key.
let javaCurveFieldBytes: [[UInt8]: Int] = {
    var m: [[UInt8]: Int] = [:]
    let secg: [(UInt8, Int)] = [(6, 14), (7, 14), (28, 16), (29, 16), (9, 20), (8, 20), (30, 20), (31, 24), (32, 28), (33, 28),
                                (10, 32), (4, 15), (5, 15), (22, 17), (23, 17), (1, 21), (2, 21), (15, 21), (24, 25), (25, 25),
                                (26, 30), (27, 30), (3, 30)]
    for (arc, size) in secg { m[[0x2B, 0x81, 0x04, 0x00, arc]] = size }
    for (arc, size) in [(UInt8(1), 24), (2, 24), (3, 24), (4, 30), (5, 30), (6, 30), (7, 32)] {
        m[[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, arc]] = size
    }
    for (arc, size) in [(UInt8(5), 24), (6, 24), (7, 24), (11, 30), (12, 30), (13, 30)] {
        m[[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x00, arc]] = size
    }
    for (arc, size) in [(UInt8(1), 20), (3, 24), (5, 28), (7, 32)] {
        m[[0x2B, 0x24, 0x03, 0x03, 0x02, 0x08, 0x01, 0x01, arc]] = size
    }
    return m
}()

/// Named curves the JDK knows whose coordinates do not fit 32 bytes: their keys parse, so a certificate holding one
/// is valid, but they never give a 64-byte key.
let javaLargeCurves: Set<[UInt8]> = {
    var s: Set<[UInt8]> = []
    for arc: UInt8 in [34, 35, 16, 17, 36, 37, 38, 39] { s.insert([0x2B, 0x81, 0x04, 0x00, arc]) }
    s.insert([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x00, 18])
    s.insert([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x00, 20])
    for arc: UInt8 in [9, 11, 13] { s.insert([0x2B, 0x24, 0x03, 0x03, 0x02, 0x08, 0x01, 0x01, arc]) }
    return s
}()

let ecPublicKeyOid: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
let p256Oid: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]

enum JavaKeyRead {
    /// An EC public key as the JDK reads it: the curve it names and its point's two coordinates. `nil` field size
    /// means a known curve too large for 32-byte coordinates.
    struct ECPoint { let fieldBytes: Int?; let x: [UInt8]; let y: [UInt8] }

    /// X509Key.parse with an EC algorithm: throws where the JDK's EC KeyFactory refuses the key.
    static func ecPublicKey(algorithm: JAlgorithmId, bits: [UInt8]) throws -> ECPoint {
        guard algorithm.oid == ecPublicKeyOid else { throw JavaDerError(why: "not EC") }
        guard let params = algorithm.params, params.tag == 0x06 else { throw JavaDerError(why: "no named curve") }
        let curve = try JDerValue(tag: 0x06, content: params.content).oid()
        let size: Int?
        if let s = javaCurveFieldBytes[curve] { size = s }
        else if javaLargeCurves.contains(curve) { size = nil }
        else { throw JavaDerError(why: "unknown curve") }
        guard let first = bits.first, first == 4 else { throw JavaDerError(why: "only uncompressed points") }
        let n = (bits.count - 1) / 2
        if let size {
            guard n == size else { throw JavaDerError(why: "point does not match field size") }
            return ECPoint(fieldBytes: size, x: Array(bits[1..<(1 + n)]), y: Array(bits[(1 + n)..<(1 + 2 * n)]))
        }
        // A large curve: its exact field size only matters to say the key is valid, and no output depends on it.
        let large: [[UInt8]: Int] = [[0x2B, 0x81, 0x04, 0x00, 34]: 48, [0x2B, 0x81, 0x04, 0x00, 35]: 66,
                                     [0x2B, 0x81, 0x04, 0x00, 16]: 36, [0x2B, 0x81, 0x04, 0x00, 17]: 36,
                                     [0x2B, 0x81, 0x04, 0x00, 36]: 52, [0x2B, 0x81, 0x04, 0x00, 37]: 52,
                                     [0x2B, 0x81, 0x04, 0x00, 38]: 72, [0x2B, 0x81, 0x04, 0x00, 39]: 72,
                                     [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x00, 18]: 45, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x00, 20]: 54,
                                     [0x2B, 0x24, 0x03, 0x03, 0x02, 0x08, 0x01, 0x01, 9]: 40,
                                     [0x2B, 0x24, 0x03, 0x03, 0x02, 0x08, 0x01, 0x01, 11]: 48,
                                     [0x2B, 0x24, 0x03, 0x03, 0x02, 0x08, 0x01, 0x01, 13]: 64]
        guard n == large[curve] else { throw JavaDerError(why: "point does not match field size") }
        return ECPoint(fieldBytes: nil, x: [], y: [])
    }

    /// SubjectPublicKeyInfo as X509Key.parse reads it: the algorithm and the key bits; nothing may follow.
    static func spki(_ v: JDerValue) throws -> (JAlgorithmId, [UInt8]) {
        guard v.tag == 0x30 else { throw JavaDerError(why: "corrupt subject key") }
        var s = v.stream
        let algorithm = try JAlgorithmId(try s.value())
        let bits = try s.value().unalignedBitString().bits
        if s.available > 0 { throw JavaDerError(why: "excess subject key") }
        return (algorithm, bits)
    }

    /// `KeyFactory("EC").generatePublic(X509EncodedKeySpec(encoded))`; the whole input is one DER value.
    static func x509EncodedEC(_ encoded: [UInt8]) throws -> ECPoint {
        var s = JDerStream(encoded)
        let v = try s.value()
        if s.available > 0 { throw JavaDerError(why: "extra data") }
        let (algorithm, bits) = try spki(v)
        return try ecPublicKey(algorithm: algorithm, bits: bits)
    }

    /// `CertificateFactory("X.509").generateCertificate`: the certificate's EC key, or nil when it is valid but
    /// its key is not EC. Throws where the JDK refuses the certificate.
    static func certificateKey(_ input: [UInt8]) throws -> ECPoint? {
        // X509Factory.readOneBlock: one DER block starting with SEQUENCE; anything after it is ignored.
        var outer = JDerStream(input)
        guard try outer.byte() == 0x30 else { throw JavaDerError(why: "not DER") }
        let first = try outer.byte()
        if first == 0x80 { throw JavaDerError(why: "indefinite") }
        var n = Int(first)
        if first >= 0x80 {
            let count = Int(first & 0x7F)
            guard count <= 4 else { throw JavaDerError(why: "too huge") }
            n = 0
            for i in 0..<count {
                let b = try outer.byte()
                if count == 4 && i == 0 && b > 127 { throw JavaDerError(why: "a little huge") }
                n = n << 8 | Int(b)
            }
        }
        guard n <= outer.available else { throw JavaDerError(why: "incomplete") }
        let cert = JDerValue(tag: 0x30, content: Array(input[outer.at..<(outer.at + n)]))

        let seq = try cert.elements()
        guard seq.count == 3 else { throw JavaDerError(why: "signed overrun") }
        guard seq[0].tag == 0x30 else { throw JavaDerError(why: "signed fields invalid") }
        let sigAlg = try JAlgorithmId(seq[1])
        _ = try seq[2].unalignedBitString()
        let key = try certInfo(seq[0], sigAlg: sigAlg)
        return key
    }

    private static func time(_ v: JDerValue) throws {
        let generalized: Bool
        switch v.tag {
        case 0x17: generalized = false
        case 0x18: generalized = true
        default: throw JavaDerError(why: "invalid validity time")
        }
        let c = v.content
        var len = c.count
        guard len >= 11 && len <= 17 else { throw JavaDerError(why: "DER time length error") }
        var pos = 0
        func digit() throws -> Int {
            guard pos < c.count, c[pos] >= 0x30, c[pos] <= 0x39 else { throw JavaDerError(why: "invalid format") }
            defer { pos += 1 }
            return Int(c[pos] - 0x30)
        }
        func two() throws -> Int { let a = try digit(); return a * 10 + (try digit()) }
        if generalized { _ = try two(); _ = try two(); len -= 2 } else { _ = try two() }
        let month = try two(), day = try two(), hour = try two(), minute = try two()
        len -= 10
        var second = 0
        if len > 2 {
            second = try two()
            len -= 2
            if generalized, pos < c.count, c[pos] == 0x2E || c[pos] == 0x2C {
                len -= 1
                if len == 0 { throw JavaDerError(why: "invalid fractional seconds") }
                pos += 1
                var precision = 0
                while pos < c.count, c[pos] != 0x5A, c[pos] != 0x2B, c[pos] != 0x2D {
                    _ = try digit()
                    precision += 1
                    len -= 1
                    if len == 0 { throw JavaDerError(why: "invalid fractional seconds") }
                }
                if pos >= c.count { throw JavaDerError(why: "short") }
                if precision == 0 { throw JavaDerError(why: "invalid fractional seconds") }
            }
        }
        if month == 0 || day == 0 || month > 12 || day > 31 || hour >= 24 || minute >= 60 || second >= 60 {
            throw JavaDerError(why: "invalid format")
        }
        guard len == 1 || len == 5 else { throw JavaDerError(why: "invalid offset") }
        guard pos < c.count else { throw JavaDerError(why: "short") }
        let sign = c[pos]
        pos += 1
        switch sign {
        case 0x2B, 0x2D:
            guard len == 5 else { throw JavaDerError(why: "invalid offset") }
            let hr = try two(), min = try two()
            if hr >= 24 || min >= 60 { throw JavaDerError(why: "invalid offset") }
        case 0x5A:
            guard len == 1 else { throw JavaDerError(why: "invalid format") }
        default:
            throw JavaDerError(why: "garbage offset")
        }
    }

    /// X500Name: a SEQUENCE of SETs of SEQUENCE {OID, value}; whether it names anything at all.
    private static func name(_ v: JDerValue) throws -> Bool {
        guard v.tag == 0x30 else { throw JavaDerError(why: "sequence tag error") }
        var any = false
        for rdn in try v.elements() {
            guard rdn.tag == 0x31 else { throw JavaDerError(why: "X500 RDN") }
            for ava in try rdn.elements() {
                guard ava.tag == 0x30 else { throw JavaDerError(why: "AVA not a sequence") }
                var s = ava.stream
                _ = try s.value().oid()
                _ = try s.value()
                if s.available > 0 { throw JavaDerError(why: "AVA, extra bytes") }
                any = true
            }
        }
        return any
    }

    private static let basicConstraintsOid: [UInt8] = [0x55, 0x1D, 0x13]
    private static let subjectAltNameOid: [UInt8] = [0x55, 0x1D, 0x11]

    private static func certInfo(_ tbs: JDerValue, sigAlg: JAlgorithmId) throws -> ECPoint? {
        var s = tbs.stream
        var version = 0
        var tmp = try s.value()
        if tmp.isContextSpecific(0) {
            if tmp.isConstructed {
                var inner = tmp.stream
                version = try inner.value().integer()
                if inner.available > 0 { throw JavaDerError(why: "X.509 version, bad format") }
            }
            tmp = try s.value()
        }
        guard tmp.tag == 0x02 else { throw JavaDerError(why: "serial not an integer") }
        try JDerValue.checkInteger(tmp.content)
        let algorithm = try JAlgorithmId(try s.value())
        guard try name(try s.value()) else { throw JavaDerError(why: "empty issuer DN") }
        let validity = try s.value()
        guard validity.tag == 0x30 else { throw JavaDerError(why: "validity tag") }
        guard !validity.content.isEmpty else { throw JavaDerError(why: "no validity data") }
        let times = try validity.elements()
        guard times.count == 2 else { throw JavaDerError(why: "invalid validity") }
        try time(times[0])
        try time(times[1])
        let subjectNamed = try name(try s.value())
        if version == 0 && !subjectNamed { throw JavaDerError(why: "empty subject DN in v1") }
        let (keyAlg, bits) = try spki(try s.value())
        var key: ECPoint? = nil
        if keyAlg.oid == ecPublicKeyOid { key = try ecPublicKey(algorithm: keyAlg, bits: bits) }

        var extensions: [(oid: [UInt8], critical: Bool)]? = nil
        if s.available > 0 {
            if version == 0 { throw JavaDerError(why: "no more data allowed for version 1 certificate") }
            tmp = try s.value()
            var done = false
            if tmp.isContextSpecific(1) {
                _ = try tmp.unalignedBitString(implicit: true)
                if s.available == 0 { done = true } else { tmp = try s.value() }
            }
            if !done && tmp.isContextSpecific(2) {
                _ = try tmp.unalignedBitString(implicit: true)
                if s.available == 0 { done = true } else { tmp = try s.value() }
            }
            if !done {
                if version != 2 { throw JavaDerError(why: "extensions not allowed in v2 certificate") }
                if tmp.isConstructed && tmp.isContextSpecific(3) { extensions = try parseExtensions(tmp) }
            }
        }
        if !subjectNamed {
            guard let extensions, extensions.contains(where: { $0.oid == subjectAltNameOid && $0.critical }) else {
                throw JavaDerError(why: "subject field is empty")
            }
        }
        guard algorithm == sigAlg else { throw JavaDerError(why: "signature algorithm mismatch") }
        return key
    }

    private static func parseExtensions(_ v: JDerValue) throws -> [(oid: [UInt8], critical: Bool)] {
        var s = v.stream
        var out: [(oid: [UInt8], critical: Bool)] = []
        for ext in try s.elements(0x30) {
            guard ext.tag == 0x30 || ext.tag == 0x31 else { throw JavaDerError(why: "extension tag") }
            var e = ext.stream
            let oid = try e.value().oid()
            var val = try e.value()
            var critical = false
            if val.tag == 0x01 {
                guard val.content.count == 1 else { throw JavaDerError(why: "boolean length") }
                critical = val.content[0] != 0
                val = try e.value()
            }
            let body = try val.octetString()
            if oid == basicConstraintsOid {
                do { try basicConstraints(body) } catch {
                    if critical { throw error }
                    continue
                }
            } else if let shape = knownExtensionShapes[oid] {
                // The JDK parses every extension it knows (OIDMap); a critical one that fails fails the certificate.
                // Only the outer shape is checked here (approximation: a deeper fault in a critical known extension
                // other than BasicConstraints is accepted, where the JDK may refuse it).
                if !((try? extensionShape(body, shape)) ?? false) {
                    if critical { throw JavaDerError(why: "critical extension does not parse") }
                    continue
                }
            }
            if out.contains(where: { $0.oid == oid }) { throw JavaDerError(why: "duplicate extensions") }
            out.append((oid, critical))
        }
        return out
    }

    enum ExtensionShape { case tag(UInt8), sequenceOf(UInt8), sequenceOfContext, sequenceOfTags(Set<UInt8>), policyConstraints }

    /// The extensions in the JDK's OIDMap (other than BasicConstraints) and the outer shape each parser needs.
    private static let knownExtensionShapes: [[UInt8]: ExtensionShape] = {
        var m: [[UInt8]: ExtensionShape] = [:]
        func ce(_ n: UInt8) -> [UInt8] { [0x55, 0x1D, n] }
        m[ce(14)] = .tag(0x04)                    // SubjectKeyIdentifier
        m[ce(15)] = .tag(0x03)                    // KeyUsage
        m[ce(16)] = .sequenceOfTags([0x80, 0x81])                                       // PrivateKeyUsage
        let generalNames: Set<UInt8> = [0xA0, 0x81, 0x82, 0xA3, 0xA4, 0xA5, 0x86, 0x87, 0x88]
        m[ce(17)] = .sequenceOfTags(generalNames)  // SubjectAlternativeName (GeneralNames)
        m[ce(18)] = .sequenceOfTags(generalNames)  // IssuerAlternativeName
        m[ce(20)] = .tag(0x02)                    // CRLNumber
        m[ce(21)] = .tag(0x0A)                    // CRLReasonCode
        m[ce(24)] = .tag(0x18)                    // InvalidityDate
        m[ce(27)] = .tag(0x02)                    // DeltaCRLIndicator
        m[ce(28)] = .sequenceOfContext            // IssuingDistributionPoint
        m[ce(29)] = .sequenceOfTags(generalNames)  // CertificateIssuer
        m[ce(30)] = .sequenceOfTags([0xA0, 0xA1])  // NameConstraints
        m[ce(31)] = .sequenceOf(0x30)             // CRLDistributionPoints
        m[ce(32)] = .sequenceOf(0x30)             // CertificatePolicies
        m[ce(33)] = .sequenceOf(0x30)             // PolicyMappings
        m[ce(35)] = .sequenceOfTags([0x80, 0xA1, 0x82])   // AuthorityKeyIdentifier
        m[ce(36)] = .policyConstraints            // PolicyConstraints: [0]/[1] primitive INTEGERs
        m[ce(37)] = .sequenceOf(0x06)             // ExtendedKeyUsage
        m[ce(46)] = .sequenceOf(0x30)             // FreshestCRL
        m[ce(54)] = .tag(0x02)                    // InhibitAnyPolicy
        m[[0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x01]] = .sequenceOf(0x30)   // AuthorityInfoAccess
        m[[0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x0B]] = .sequenceOf(0x30)   // SubjectInfoAccess
        return m
    }()

    private static func extensionShape(_ body: [UInt8], _ shape: ExtensionShape) throws -> Bool {
        var s = JDerStream(body)
        let v = try s.value()
        switch shape {
        case .tag(let t): return v.tag == t
        case .sequenceOf(let t):
            guard v.tag == 0x30 else { return false }
            return try v.elements().allSatisfy { $0.tag == t }
        case .sequenceOfContext:
            guard v.tag == 0x30 else { return false }
            return try v.elements().allSatisfy { $0.tag & 0xC0 == 0x80 }
        case .sequenceOfTags(let tags):
            guard v.tag == 0x30 else { return false }
            return try v.elements().allSatisfy { tags.contains($0.tag) }
        case .policyConstraints:
            guard v.tag == 0x30 else { return false }
            return try v.elements().allSatisfy { e in
                guard e.tag == 0x80 || e.tag == 0x81 else { return false }
                return (try? JDerValue(tag: 0x02, content: e.content).integer()) != nil
            }
        }
    }

    private static func basicConstraints(_ body: [UInt8]) throws {
        var s = JDerStream(body)
        let v = try s.value()
        guard v.tag == 0x30 else { throw JavaDerError(why: "invalid BasicConstraints") }
        var d = v.stream
        if d.available == 0 { return }
        var opt = try d.value()
        if opt.tag != 0x01 { return }
        guard opt.content.count == 1 else { throw JavaDerError(why: "boolean length") }
        if d.available == 0 { return }
        opt = try d.value()
        guard opt.tag == 0x02 else { throw JavaDerError(why: "invalid BasicConstraints") }
        _ = try opt.integer()
    }

    /// PKCS8Key and ECPrivateKeyImpl: the curve OID and the private scalar's bytes, as written.
    static func pkcs8EC(_ encoded: [UInt8]) throws -> (curve: [UInt8], scalar: [UInt8]) {
        var top = JDerStream(encoded)
        let v = try top.value()
        if top.available > 0 { throw JavaDerError(why: "extra data") }
        guard v.tag == 0x30 else { throw JavaDerError(why: "invalid key format") }
        var s = v.stream
        let version = try s.value().integer()
        guard version == 0 || version == 1 else { throw JavaDerError(why: "unknown version") }
        let algorithm = try JAlgorithmId(try s.value())
        let material = try s.value().octetString()
        if s.available > 0 {
            var t = try s.value()
            var done = false
            if t.isContextSpecific(0) {
                if s.available == 0 { done = true } else { t = try s.value() }
            }
            if !done {
                guard version == 1 else { throw JavaDerError(why: "extra bytes") }
                guard t.isContextSpecific(1) else { throw JavaDerError(why: "invalid context tag") }
                _ = try t.unalignedBitString(implicit: true)
                if s.available > 0 { throw JavaDerError(why: "extra bytes") }
            }
        }
        var m = JDerStream(material)
        let inner = try m.value()
        guard inner.tag == 0x30 else { throw JavaDerError(why: "not a SEQUENCE") }
        var d = inner.stream
        guard try d.value().integer() == 1 else { throw JavaDerError(why: "version must be 1") }
        let scalar = try d.value().octetString()
        while d.available > 0 {
            let value = try d.value()
            guard value.isContextSpecific(0) || value.isContextSpecific(1) else { throw JavaDerError(why: "unexpected value") }
            if value.isContextSpecific(1) {
                // OpenJDK 25 reads the public key in [1] as a BIT STRING (its value is not checked against the scalar).
                var p = value.stream
                _ = try p.value().unalignedBitString()
            }
        }
        guard algorithm.oid == ecPublicKeyOid, let params = algorithm.params, params.tag == 0x06 else {
            throw JavaDerError(why: "EC domain parameters must be encoded in the algorithm identifier")
        }
        let curve = try JDerValue(tag: 0x06, content: params.content).oid()
        guard javaCurveFieldBytes[curve] != nil || javaLargeCurves.contains(curve) else { throw JavaDerError(why: "unknown curve") }
        return (curve, scalar)
    }
}
