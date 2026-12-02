/// Ported from core/identity Http.kt: Python's `urllib.parse.urlencode(fields)` for a dict of strings, in insertion order.
public func pyUrlencode(_ fields: [(String, String)]) -> String {
    fields.map { pyQuotePlus($0.0) + "=" + pyQuotePlus($0.1) }.joined(separator: "&")
}

/// Python's `urllib.parse.quote_plus`, which `urlencode` applies to every key and value.
func pyQuotePlus(_ value: String) -> String {
    let hex = Array("0123456789ABCDEF".utf8)
    var out: [UInt8] = []
    for b in value.utf8 {
        switch b {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x5F, 0x2E, 0x2D, 0x7E: out.append(b)
        case 0x20: out.append(0x2B)
        default: out += [0x25, hex[Int(b >> 4)], hex[Int(b & 0x0F)]]
        }
    }
    return String(decoding: out, as: UTF8.self)
}
