import Foundation

/// Android JSONTokener syntax as used by TransportsKt.messages. The Android
/// constructors consume a single value and leave any trailing text unread.
func mcpParsedMessages(_ text: String) -> [KJson] {
    let trimmed = kotlinTrim(text)
    var reader = McpTokener(trimmed)
    guard let value = try? reader.value(depth: 0) else { return [] }
    if trimmed.utf8.first == 91 { return value.array?.filter { $0.object != nil } ?? [] }
    return value.object == nil ? [] : [value]
}

private struct McpTokener {
    enum Invalid: Error { case syntax }
    let units: [UInt16]
    var pos: Int
    static let delimiters = Set("{}[]/\\:,=;# \t\u{c}\r\n".utf16)

    init(_ text: String) {
        units = Array(text.utf16)
        pos = units.first == 0xfeff ? 1 : 0
    }

    mutating func clean() throws -> UInt16 {
        while pos < units.count {
            let c = units[pos]
            pos += 1
            switch c {
            case 9, 10, 13, 32: continue
            case 35: skipLine()
            case 47 where pos < units.count && units[pos] == 47: skipLine()
            case 47 where pos < units.count && units[pos] == 42:
                pos += 1
                while pos + 1 < units.count && !(units[pos] == 42 && units[pos + 1] == 47) { pos += 1 }
                guard pos + 1 < units.count else { throw Invalid.syntax }
                pos += 2
            default: return c
            }
        }
        throw Invalid.syntax
    }

    mutating func skipLine() {
        while pos < units.count && units[pos] != 13 && units[pos] != 10 { pos += 1 }
    }

    mutating func value(depth: Int) throws -> KJson {
        guard depth <= 256 else { throw Invalid.syntax }
        switch try clean() {
        case 123: return try object(depth: depth + 1)
        case 91: return try array(depth: depth + 1)
        case let quote where quote == 34 || quote == 39: return .string(try string(quote))
        default:
            pos -= 1
            let start = pos
            while pos < units.count && !Self.delimiters.contains(units[pos]) { pos += 1 }
            guard pos > start else { throw Invalid.syntax }
            return literal(String(decoding: units[start..<pos], as: UTF16.self))
        }
    }

    func literal(_ word: String) -> KJson {
        switch word.lowercased() {
        case "null": return .null
        case "true": return .literal("true")
        case "false": return .literal("false")
        default: break
        }
        let (digits, radix): (String, Int)
        if word.hasPrefix("0x") || word.hasPrefix("0X") { (digits, radix) = (String(word.dropFirst(2)), 16) }
        else if word.hasPrefix("0") && word.utf16.count > 1 { (digits, radix) = (String(word.dropFirst()), 8) }
        else { (digits, radix) = (word, 10) }
        if !word.contains("."), let integer = kotlinParseInteger(digits, radix: radix) { return .literal(String(integer)) }
        if let number = kotlinToDouble(word) { return .literal(javaDoubleToString(number)) }
        return .string(word)
    }

    mutating func string(_ quote: UInt16) throws -> String {
        var result: [UInt16] = []
        while pos < units.count {
            let c = units[pos]
            pos += 1
            if c == quote { return String(decoding: result, as: UTF16.self) }
            if c != 92 { result.append(c); continue }
            guard pos < units.count else { throw Invalid.syntax }
            let e = units[pos]
            pos += 1
            switch e {
            case 98: result.append(8)
            case 116: result.append(9)
            case 110: result.append(10)
            case 102: result.append(12)
            case 114: result.append(13)
            case 117:
                guard pos + 4 <= units.count,
                      let n = kotlinParseInteger(String(decoding: units[pos..<pos+4], as: UTF16.self), radix: 16) else { throw Invalid.syntax }
                result.append(UInt16(truncatingIfNeeded: n))
                pos += 4
            default: result.append(e)
            }
        }
        throw Invalid.syntax
    }

    mutating func object(depth: Int) throws -> KJson {
        var entries = KMap<KJson>()
        if try clean() == 125 { return .object(entries) }
        pos -= 1
        while true {
            guard case .string(let key) = try value(depth: depth) else { throw Invalid.syntax }
            let separator = try clean()
            guard separator == 58 || separator == 61 else { throw Invalid.syntax }
            if pos < units.count && units[pos] == 62 { pos += 1 }
            let v = try value(depth: depth)
            if case .literal(let token) = v, ["NaN", "Infinity", "-Infinity"].contains(token) { throw Invalid.syntax }
            entries[key] = v
            switch try clean() {
            case 125: return .object(entries)
            case 44, 59: continue
            default: throw Invalid.syntax
            }
        }
    }

    mutating func array(depth: Int) throws -> KJson {
        var items: [KJson] = []
        var trailing = false
        while true {
            switch try clean() {
            case 93:
                if trailing { items.append(.null) }
                return .array(items)
            case 44, 59: items.append(.null); trailing = true; continue
            default: pos -= 1
            }
            items.append(try value(depth: depth))
            switch try clean() {
            case 93: return .array(items)
            case 44, 59: trailing = true
            default: throw Invalid.syntax
            }
        }
    }
}

