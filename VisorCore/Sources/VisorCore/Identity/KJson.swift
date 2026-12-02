import Foundation

/// kotlinx-serialization's `JsonElement`, as `Json.parseToJsonElement` (default, not lenient) builds it.
/// Objects keep first-insertion order; a repeated key keeps its first place and takes the last value.
/// `.literal` is a primitive that was not quoted: a number, true/false, or any bare word kotlinx accepts ("abc").
public indirect enum KJson: Equatable {
    case null
    case string(String)
    case literal(String)
    case array([KJson])
    case object(KMap<KJson>)

    /// `JsonPrimitive.content`; nil for arrays and objects (where Kotlin's `.jsonPrimitive` throws).
    public var content: String? {
        switch self {
        case .null: return "null"
        case .string(let s), .literal(let s): return s
        case .array, .object: return nil
        }
    }

    /// `(this as? JsonPrimitive)?.contentOrNull`: nil for null, arrays and objects.
    public var contentOrNull: String? {
        if case .null = self { return nil }
        return content
    }

    public var isPrimitive: Bool {
        switch self { case .array, .object: return false; default: return true }
    }

    public var object: KMap<KJson>? { if case .object(let o) = self { return o }; return nil }
    public var array: [KJson]? { if case .array(let a) = self { return a }; return nil }

    public subscript(key: String) -> KJson? { object?[key] }

    public enum ParseError: Error, Equatable { case syntax(String, at: Int) }

    public static func parse(_ text: String) throws -> KJson {
        var r = Reader(Array(text.utf16))
        let v = try r.value()
        r.skipSpace()
        guard r.at == r.text.count else { throw ParseError.syntax("trailing text", at: r.at) }
        return v
    }

    enum TokenClass { case other, space, punctuation, invalid }

    /// kotlinx's character classes: only space, tab, LF and CR are white space; units below 0x20 are invalid;
    /// `, : { } [ ] " \` end a bare word; everything else (and all of 0x7E up) belongs to one.
    static func tokenClass(_ c: UInt16) -> TokenClass {
        if c >= 0x7E { return .other }
        switch c {
        case 0x09, 0x0A, 0x0D, 0x20: return .space
        case 0x2C, 0x3A, 0x7B, 0x7D, 0x5B, 0x5D, 0x22, 0x5C: return .punctuation
        case 0..<0x20: return .invalid
        default: return .other
        }
    }

    struct Reader {
        let text: [UInt16]
        var at = 0
        init(_ text: [UInt16]) { self.text = text }

        func fail(_ why: String) -> ParseError { .syntax(why, at: at) }

        mutating func skipSpace() { while at < text.count, KJson.tokenClass(text[at]) == .space { at += 1 } }

        mutating func value() throws -> KJson {
            skipSpace()
            guard at < text.count else { throw fail("unexpected end") }
            switch text[at] {
            case 0x7B: return try object()
            case 0x5B: return try array()
            case 0x22: return .string(try string())
            default:
                let start = at
                while at < text.count, KJson.tokenClass(text[at]) == .other { at += 1 }
                guard at > start else { throw fail("expected a value") }
                let word = String(decoding: text[start..<at], as: UTF16.self)
                return word == "null" ? .null : .literal(word)
            }
        }

        mutating func object() throws -> KJson {
            at += 1
            var map = KMap<KJson>()
            skipSpace()
            if at < text.count, text[at] == 0x7D { at += 1; return .object(map) }
            while true {
                skipSpace()
                guard at < text.count, text[at] == 0x22 else { throw fail("expected a quoted key") }
                let key = try string()
                skipSpace()
                guard at < text.count, text[at] == 0x3A else { throw fail("expected ':'") }
                at += 1
                map[key] = try value()
                skipSpace()
                guard at < text.count else { throw fail("unclosed object") }
                if text[at] == 0x2C { at += 1; continue }
                if text[at] == 0x7D { at += 1; return .object(map) }
                throw fail("expected ',' or '}'")
            }
        }

        mutating func array() throws -> KJson {
            at += 1
            var items: [KJson] = []
            skipSpace()
            if at < text.count, text[at] == 0x5D { at += 1; return .array(items) }
            while true {
                items.append(try value())
                skipSpace()
                guard at < text.count else { throw fail("unclosed array") }
                if text[at] == 0x2C { at += 1; continue }
                if text[at] == 0x5D { at += 1; return .array(items) }
                throw fail("expected ',' or ']'")
            }
        }

        mutating func string() throws -> String {
            at += 1
            var out: [UInt16] = []
            while true {
                guard at < text.count else { throw fail("unclosed string") }
                let c = text[at]
                at += 1
                if c == 0x22 { return String(decoding: out, as: UTF16.self) }
                guard c == 0x5C else { out.append(c); continue }
                guard at < text.count else { throw fail("unclosed escape") }
                let e = text[at]
                at += 1
                switch e {
                case 0x62: out.append(0x08)
                case 0x74: out.append(0x09)
                case 0x6E: out.append(0x0A)
                case 0x66: out.append(0x0C)
                case 0x72: out.append(0x0D)
                case 0x22, 0x5C, 0x2F: out.append(e)
                case 0x75:
                    guard at + 4 <= text.count else { throw fail("short \\u escape") }
                    var v: UInt16 = 0
                    for k in 0..<4 {
                        let h = text[at + k]
                        let n: UInt16
                        switch h {
                        case 0x30...0x39: n = h - 0x30
                        case 0x61...0x66: n = h - 0x61 + 10
                        case 0x41...0x46: n = h - 0x41 + 10
                        default: throw fail("bad \\u escape")
                        }
                        v = v << 4 | n
                    }
                    at += 4
                    out.append(v)
                default: throw fail("bad escape")
                }
            }
        }
    }
}

/// Python's `json.dumps(value)` as provision/PyJson.kt writes it: `, ` and `: ` separators, ASCII only.
/// Like the Kotlin (and unlike Python), it escapes U+007F too.
public func pyJsonDumps(_ element: KJson) -> String {
    var out = ""
    pyJsonWrite(element, &out)
    return out
}

private func pyJsonWrite(_ element: KJson, _ out: inout String) {
    switch element {
    case .null: out += "null"
    case .literal(let s): out += s
    case .string(let s): pyJsonString(s, &out)
    case .array(let a):
        out += "["
        for (i, v) in a.enumerated() {
            if i > 0 { out += ", " }
            pyJsonWrite(v, &out)
        }
        out += "]"
    case .object(let o):
        out += "{"
        for (i, (k, v)) in o.entries.enumerated() {
            if i > 0 { out += ", " }
            pyJsonString(k, &out)
            out += ": "
            pyJsonWrite(v, &out)
        }
        out += "}"
    }
}

/// The string form: over UTF-16 units, so a character past the BMP comes out as its surrogate pair.
func pyJsonString(_ value: String, _ out: inout String) {
    out += "\""
    for c in value.utf16 {
        switch c {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case 0..<0x20, 0x7F...:
            let h = String(c, radix: 16)
            out += "\\u" + String(repeating: "0", count: 4 - h.count) + h
        default: out.unicodeScalars.append(Unicode.Scalar(UInt8(c)))
        }
    }
    out += "\""
}
