import Foundation

public enum AssistantDiagnostics {
    public static func slot(_ slots: ThriftValue?, _ name: String) -> String {
        guard case .map(let names) = slots, case .list(let list) = names[.string(name)],
              case .structure(let fields) = list.first else { return "" }
        switch fields[4] {
        case .string(let text): return kotlinTrim(text)
        case .binary(let bytes): return kotlinTrim(String(decoding: bytes, as: UTF8.self))
        default: return ""
        }
    }

    public static func isUuid(_ text: String) -> Bool {
        text.utf16.count == 36 && text.utf16.filter { $0 == 45 }.count == 4
    }

    public static func plain(_ text: String) -> String {
        let lettersAndDigits = text.utf16.filter { unit in
            guard let scalar = UnicodeScalar(unit) else { return false }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter,
                 .modifierLetter, .decimalNumber: return true
            default: return false
            }
        }
        return String(decoding: lettersAndDigits, as: UTF16.self).lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    public static func hex(_ bytes: [UInt8]) -> String { Thrift.hex(Array(bytes.prefix(24))) }

    public static func describe(_ body: [UInt8]) -> String {
        guard let fields = try? Thrift.loads(body) else { return hex(body) }
        return describeRead(fields)
    }

    public static func describeRead(_ fields: ThriftStruct) -> String {
        let entries = fields.entries.map { "\($0.key)=" + short($0.value) }
        return "{" + entries.joined(separator: " ") + "}"
    }

    private static func key(_ k: ThriftKey) -> String {
        switch k {
        case .string(let s), .opaque(let s): return s
        case .int(let i): return String(i)
        case .long(let i): return String(i)
        }
    }

    private static func quoted(_ text: String, _ limit: Int) -> String {
        "\"" + String(decoding: text.utf16.prefix(limit), as: UTF16.self) + "\""
    }

    private static func short(_ value: ThriftValue) -> String {
        switch value {
        case .bool(let b): return String(b)
        case .i8(let n): return String(n)
        case .int(let n): return String(n)
        case .double(let d): return javaDoubleToString(d)
        case .string(let s): return isUuid(s) ? "uuid" : quoted(s, 40)
        case .binary(let b): return "\(b.count)B"
        case .structure(let f): return "{" + f.keys.map(String.init).joined(separator: ",") + "}"
        case .map(let m): return "{" + m.keys.map(key).joined(separator: ",") + "}"
        case .list(let list): return "[\(list.count)]"
        }
    }

    public static func deep(_ value: ThriftValue?, depth: Int = 0) -> String {
        guard depth <= 6 else { return "…" }
        guard let value else { return "null" }
        switch value {
        case .binary(let data):
            guard let fields = try? Thrift.loads(data) else { return "\(data.count)B" }
            return deep(.structure(fields), depth: depth + 1)
        case .string(let s): return quoted(s, 120)
        case .list(let items): return "[" + items.map { deep($0, depth: depth+1) }.joined(separator: ", ") + "]"
        case .map(let map):
            return "{" + map.entries.map { key($0.key) + "=" + deep($0.value, depth: depth+1) }.joined(separator: ", ") + "}"
        case .structure(let f):
            return "{" + f.entries.map { String($0.key) + "=" + deep($0.value, depth: depth+1) }.joined(separator: ", ") + "}"
        default: return short(value)
        }
    }

    /// The locale update is either bare UTF-8 or a one-byte-length field.
    public static func parseLocale(_ payload: [UInt8]) -> String {
        let wrapped = payload.count > 2 && payload[0] == 10 && Int(Int8(bitPattern: payload[1])) == payload.count - 2
        var tag = kotlinTrim(String(decoding: payload.dropFirst(wrapped ? 2 : 0), as: UTF8.self)).replacingOccurrences(of: "_", with: "-")
        let oldTags = ["i-klingon":"tlh", "no-bok":"nb", "no-nyn":"nn", "zh-min-nan":"nan",
                       "i-lux":"lb", "i-navajo":"nv", "i-hak":"hak","i-bnn":"bnn","i-pwn":"pwn",
                       "i-tao":"tao","i-tay":"tay","i-tsu":"tsu","art-lojban":"jbo","zh-hakka":"hak",
                       "zh-xiang":"hsn","zh-guoyu":"cmn","sgn-be-fr":"sfb","sgn-be-nl":"vgt","sgn-ch-de":"sgg",
                       "en-gb-oed":"en-GB-x-oed","cel-gaulish":"xtg-x-cel-gaulish","zh-min":"nan-x-zh-min"]
        tag = oldTags[tag.lowercased()] ?? tag
        let base = localeOf(tag)
        guard !base.language.isEmpty && base.language != "und" else { return "en-US" }
        let language = ["iw":"he","in":"id","ji":"yi"][base.language] ?? base.language
        var fields = [language] + [base.script, base.region].filter { !$0.isEmpty } + base.variants
        let parts = tag.lowercased().components(separatedBy: "-")
        // Each accepted base subtag contributes one component, except extlangs folded into the language.
        var i = 1
        while i < parts.count && parts[0].count <= 3 && i <= 3 && parts[i].count == 3 &&
                parts[i].utf8.allSatisfy({ (97...122).contains($0) }) { i += 1 }
        i += fields.count - 1
        var extensions: [String: [String]] = [:]
        while i < parts.count && parts[i].utf8.count == 1 && alnum(parts[i]) {
            let id = parts[i]
            i += 1
            let start = i
            let minimum = id == "x" ? 1 : 2
            while i < parts.count && (minimum...8).contains(parts[i].utf8.count) && alnum(parts[i]) { i += 1 }
            guard i > start else { break }
            if extensions[id] == nil { extensions[id] = Array(parts[start..<i]) }
        }
        for id in extensions.keys.sorted(by: { a,b in a == "x" ? false : b == "x" || a < b }) {
            fields += [id] + extensions[id]!
        }
        return fields.joined(separator: "-")
    }

    private static func alnum(_ code: String) -> Bool {
        code.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
    }
}

