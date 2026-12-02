import Foundation

/// Ported from core/identity Bundle.kt: what the app knows about one identity, and its JSON wire format
/// (kotlinx-serialization, `Json { ignoreUnknownKeys = true }`, compact, defaults not written).

// IdentityBundle and BundleState live in Connection/Diagnosis.swift, which core/connection needed first.

/// UTC now, as yyyy-MM-ddTHH:mm:ssZ.
public func nowIso(_ secondsSince1970: Int64 = currentUnixSeconds()) -> String {
    let days = secondsSince1970 >= 0 ? secondsSince1970 / 86400 : (secondsSince1970 - 86399) / 86400
    let secs = Int(secondsSince1970 - days * 86400)
    // Civil-from-days (Howard Hinnant).
    let z = days + 719468
    let era = (z >= 0 ? z : z - 146096) / 146097
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp < 10 ? mp + 3 : mp - 9
    let y = yoe + era * 400 + (m <= 2 ? 1 : 0)
    func two(_ v: Int64) -> String { v < 10 ? "0\(v)" : "\(v)" }
    func two(_ v: Int) -> String { v < 10 ? "0\(v)" : "\(v)" }
    let year = y < 1000 ? String(repeating: "0", count: 4 - String(y).count) + String(y) : String(y)
    return "\(year)-\(two(m))-\(two(d))T\(two(secs / 3600)):\(two(secs / 60 % 60)):\(two(secs % 60))Z"
}

public func currentUnixSeconds() -> Int64 {
    Int64((Date().timeIntervalSince1970).rounded(.down))
}

/// kotlinx-serialization's `printQuoted`: the string in quotes, with `"` and `\` escaped and the C0 controls written
/// as \b \t \n \f \r or \u00xx. Nothing else is escaped.
func kotlinxQuoted(_ s: String) -> String {
    var out = "\""
    for u in s.unicodeScalars {
        switch u.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x08: out += "\\b"
        case 0x09: out += "\\t"
        case 0x0A: out += "\\n"
        case 0x0C: out += "\\f"
        case 0x0D: out += "\\r"
        case 0..<0x20:
            let hex = String(u.value, radix: 16)
            out += "\\u00" + (hex.count == 1 ? "0" + hex : hex)
        default: out.unicodeScalars.append(u)
        }
    }
    return out + "\""
}

/// The store's contents: a JSON array of bundles.
public func bundlesToJson(_ bundles: [IdentityBundle]) -> String {
    var out = "["
    for (i, b) in bundles.enumerated() {
        if i > 0 { out += "," }
        out += "{\"private_key_pem\":" + kotlinxQuoted(javaBase64Encode(b.privateKeyPem))
        out += ",\"glasses_address\":" + kotlinxQuoted(b.glassesAddress)
        out += ",\"serial\":" + kotlinxQuoted(b.serial)
        out += ",\"created_at\":" + kotlinxQuoted(b.createdAt)
        out += ",\"provenance\":" + kotlinxQuoted(b.provenance)
        out += ",\"state\":" + kotlinxQuoted(b.state)
        if let key = b.devicePublicKey { out += ",\"device_public_key\":" + kotlinxQuoted(javaBase64Encode(key)) }
        out += "}"
    }
    return out + "]"
}

public struct BundleFormatError: Error, Equatable { public let why: String }

/// Reads the store's JSON as kotlinx's streaming decoder (`decodeFromString(ListSerializer(BundleJson))`, not lenient,
/// unknown keys ignored) reads it, which is looser than its element parser:
/// - inside an object a comma between entries is optional (`{"a":"x" "b":"y"}` reads); a leading or trailing one
///   fails; in the list, commas are required between elements, and a leading or trailing one fails;
/// - every field but `device_public_key` is required and must be a quoted string; that one may also be `null`;
///   a repeated key is decoded each time, so a bad first copy fails even when a later one is good; the last copy wins;
/// - an unknown key's value is skipped: a quoted string, a bare word, or brackets that balance (inside them only strings
///   are checked; commas, colons and other characters are passed over);
/// - base64 is read as `java.util.Base64` reads it, after the whole list has been read.
public func bundlesFromJson(_ text: String) throws -> [IdentityBundle] {
    var r = KJson.Reader(Array(text.utf16))
    func fail(_ why: String) -> BundleFormatError { BundleFormatError(why: why) }
    func peek() -> UInt16? { r.skipSpace(); return r.at < r.text.count ? r.text[r.at] : nil }
    func expect(_ c: UInt16) throws { guard peek() == c else { throw fail("expected \(c)") }; r.at += 1 }
    func tryComma() -> Bool { if peek() == 0x2C { r.at += 1; return true }; return false }
    // isValidValueStart: anything but , : } ] and the end.
    func canConsumeValue() -> Bool {
        guard let c = peek() else { return false }
        return c != 0x2C && c != 0x3A && c != 0x7D && c != 0x5D
    }
    func quoted() throws -> String {
        guard peek() == 0x22 else { throw fail("expected a quoted string") }
        do { return try r.string() } catch { throw fail("bad string") }
    }
    func isOther(_ c: UInt16) -> Bool { KJson.tokenClass(c) == .other }
    func skipElement() throws {
        guard let first = peek() else { throw fail("unexpected end") }
        if first != 0x5B && first != 0x7B {
            if first == 0x22 { _ = try quoted(); return }
            guard isOther(first) else { throw fail("expected the beginning of a string") }
            while r.at < r.text.count, isOther(r.text[r.at]) { r.at += 1 }
            return
        }
        var stack: [UInt16] = []
        while true {
            guard let c = peek() else { throw fail("unexpected end while skipping") }
            if c == 0x22 { _ = try quoted(); continue }
            switch c {
            case 0x5B, 0x7B: stack.append(c)
            case 0x5D: guard stack.last == 0x5B else { throw fail("] instead of }") }; stack.removeLast()
            case 0x7D: guard stack.last == 0x7B else { throw fail("} instead of ]") }; stack.removeLast()
            default: break
            }
            r.at += 1
            if stack.isEmpty { return }
        }
    }

    let required = ["private_key_pem", "glasses_address", "serial", "created_at", "provenance", "state"]
    var raw: [([String: String], String?)] = []
    try expect(0x5B)
    var index = -1
    while true {
        let hasComma = tryComma()
        if index == -1 && hasComma { throw fail("leading comma in the list") }
        guard canConsumeValue() else {
            if hasComma { throw fail("trailing comma in the list") }
            break
        }
        if index != -1 && !hasComma { throw fail("expected the end of the array or a comma") }
        index += 1
        try expect(0x7B)
        var fields: [String: String] = [:]
        var device: String? = nil
        var first = true
        while true {
            var hasComma = tryComma()
            if first && hasComma { throw fail("leading comma in an object") }
            first = false
            var decoded = false
            while canConsumeValue() {
                hasComma = false
                let key = try quoted()
                try expect(0x3A)
                if required.contains(key) {
                    fields[key] = try quoted()
                    decoded = true
                    break
                } else if key == "device_public_key" {
                    r.skipSpace()
                    let t = r.text, i = r.at
                    if i + 4 <= t.count, Array(t[i..<(i + 4)]) == Array("null".utf16), i + 4 == t.count || !isOther(t[i + 4]) {
                        r.at += 4
                        device = nil
                    } else {
                        device = try quoted()
                    }
                    decoded = true
                    break
                } else {
                    try skipElement()
                    hasComma = tryComma()
                }
            }
            if decoded { continue }
            if hasComma { throw fail("trailing comma in an object") }
            break
        }
        try expect(0x7D)
        for key in required where fields[key] == nil { throw fail("missing \(key)") }
        raw.append((fields, device))
    }
    try expect(0x5D)
    if peek() != nil { throw fail("trailing text") }

    func base64(_ s: String) throws -> [UInt8] {
        guard let b = javaBase64Decode(Array(s.utf8)) else { throw fail("bad base64") }
        return b
    }
    return try raw.map { fields, device in
        IdentityBundle(privateKeyPem: try base64(fields["private_key_pem"]!), glassesAddress: fields["glasses_address"]!,
                       serial: fields["serial"]!, createdAt: fields["created_at"]!, provenance: fields["provenance"]!,
                       state: fields["state"]!, devicePublicKey: try device.map(base64))
    }
}
