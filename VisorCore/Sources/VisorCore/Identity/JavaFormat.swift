import Foundation

/// JDK 19+ uses the closest decimal that round-trips, with one exception:
/// when a single significant digit suffices, it also considers two digits.
func javaDoubleToString(_ d: Double) -> String {
    if d.isNaN { return "NaN" }
    if d.isInfinite { return d.sign == .minus ? "-Infinity" : "Infinity" }
    let sign = d.sign == .minus ? "-" : ""
    if d == 0 { return sign + "0.0" }

    let magnitude = abs(d)
    let (digits, exponent) = javaDecimalParts(String(magnitude))
    if (-3..<7).contains(exponent) {
        return sign + javaPlainDecimal(digits, exponent: exponent)
    }
    let (scientificDigits, scientificExponent) = digits.count == 1
        ? javaDecimalParts(String(format: "%.1e", magnitude))
        : (digits, exponent)
    let first = scientificDigits.prefix(1)
    let rest = scientificDigits.dropFirst()
    return sign + first + "." + (rest.isEmpty ? "0" : String(rest)) + "E" + String(scientificExponent)
}

private func javaDecimalParts(_ text: String) -> (String, Int) {
    let scientific = text.split(separator: "e")
    let exponent = scientific.count == 2 ? Int(scientific[1])! : 0
    let decimal = scientific[0].split(separator: ".", omittingEmptySubsequences: false)
    let joined = decimal.joined()
    let suffix = joined.drop(while: { $0 == "0" })
    let digits = suffix.reversed().drop(while: { $0 == "0" }).reversed()
    return (String(digits), exponent + decimal[0].count - (joined.count - suffix.count) - 1)
}

private func javaPlainDecimal(_ digits: String, exponent: Int) -> String {
    let wholeLength = exponent + 1
    if wholeLength <= 0 {
        return "0." + String(repeating: "0", count: -wholeLength) + digits
    }
    if wholeLength >= digits.count {
        return digits + String(repeating: "0", count: wholeLength - digits.count) + ".0"
    }
    return digits.prefix(wholeLength) + "." + digits.dropFirst(wholeLength)
}

func javaLongToString(_ v: Int64, radix: Int) -> String {
    String(v, radix: (2...36).contains(radix) ? radix : 10)
}


struct JavaUri: Equatable {
    let scheme: String?
    let host: String?
    let port: Int32
    let path: String?
    let rawQuery: String?
    let fragment: String?
}

func javaUriParse(_ s: String) -> JavaUri? {
    let (address, rawFragment) = javaSplit(s[...].utf8, at: 35)
    if let rawFragment, !javaURIValid(rawFragment, extra: javaURIC) { return nil }
    let fragment = rawFragment.flatMap { javaPercentDecode($0, plusIsSpace: false) }

    let scheme: String?
    var remainder = address
    if let delimiter = address.firstIndex(where: { $0 == 58 || $0 == 47 || $0 == 63 }),
       address[delimiter] == 58 {
        let prefix = address[..<delimiter]
        guard javaSchemeValid(prefix) else { return nil }
        scheme = String(decoding: prefix, as: UTF8.self)
        remainder = address[address.index(after: delimiter)...]
        if remainder.first != 47 {
            guard !remainder.isEmpty, javaURIValid(remainder, extra: javaURIC) else { return nil }
            return JavaUri(scheme: scheme, host: nil, port: -1, path: nil, rawQuery: nil, fragment: fragment)
        }
    } else {
        scheme = nil
    }
    return javaHierarchicalURI(remainder, scheme: scheme, fragment: fragment)
}

private typealias JavaURIBytes = Substring.UTF8View

private let javaURIPath = Set(";/:@&=+$,".utf8)
private let javaURIC = javaURIPath.union("?[]".utf8)
private let javaURIRegistry = Set("$,;:@&=+".utf8)
private let javaURIUserInfo = javaURIRegistry.subtracting([64])
private let javaURIUnreserved = Set("-_.!~*'()".utf8)

private func javaSchemeValid(_ name: JavaURIBytes) -> Bool {
    guard let first = name.first, javaASCIIAlpha(first) else { return false }
    return name.dropFirst().allSatisfy { javaASCIIAlnum($0) || [43, 45, 46].contains($0) }
}

private func javaSplit(_ view: JavaURIBytes, at delimiter: UInt8) -> (JavaURIBytes, JavaURIBytes?) {
    guard let index = view.firstIndex(of: delimiter) else { return (view, nil) }
    return (view[..<index], view[view.index(after: index)...])
}

private func javaHierarchicalURI(_ input: JavaURIBytes, scheme: String?, fragment: String?) -> JavaUri? {
    let (rawPath, query) = javaSplit(input, at: 63)
    var path = rawPath
    var host: String?
    var port: Int32 = -1
    if path.starts(with: [47, 47]) {
        let tail = path.dropFirst(2)
        let end = tail.firstIndex(of: 47) ?? tail.endIndex
        let authority = tail[..<end]
        path = tail[end...]
        if let server = javaServer(authority) {
            (host, port) = server
        } else if !javaURIValid(authority, extra: javaURIRegistry) {
            return nil
        } else if authority.isEmpty && path.isEmpty && query == nil && fragment == nil {
            return nil
        }
    }
    guard javaURIValid(path, extra: javaURIPath),
          query.map({ javaURIValid($0, extra: javaURIC) }) ?? true else { return nil }
    return JavaUri(scheme: scheme, host: host, port: port,
                   path: javaPercentDecode(path, plusIsSpace: false),
                   rawQuery: query.map { String(decoding: $0, as: UTF8.self) }, fragment: fragment)
}

private func javaASCIIAlpha(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
private func javaASCIIDigit(_ b: UInt8) -> Bool { (48...57).contains(b) }
private func javaASCIIAlnum(_ b: UInt8) -> Bool { javaASCIIAlpha(b) || javaASCIIDigit(b) }

private func javaURIValid(_ view: JavaURIBytes, extra: Set<UInt8>) -> Bool {
    let scalars = String(decoding: view, as: UTF8.self).unicodeScalars
    var input = scalars.makeIterator()
    while let scalar = input.next() {
        if scalar == "%" {
            guard input.next().flatMap({ javaHex($0.value) }) != nil,
                  input.next().flatMap({ javaHex($0.value) }) != nil else { return false }
        } else if !javaURIScalarValid(scalar, extra: extra) {
            return false
        }
    }
    return true
}

private func javaURIScalarValid(_ scalar: Unicode.Scalar, extra: Set<UInt8>) -> Bool {
    if scalar.value < 128 {
        let byte = UInt8(scalar.value)
        return javaASCIIAlnum(byte) || javaURIUnreserved.contains(byte) || extra.contains(byte)
    }
    return scalar.value > 159 &&
        ![.spaceSeparator, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
}

private func javaServer(_ authority: JavaURIBytes) -> (String, Int32)? {
    let (first, rest) = javaSplit(authority, at: 64)
    if rest != nil && !javaURIValid(first, extra: javaURIUserInfo) { return nil }
    guard let (host, suffix) = javaSplitHost(rest ?? first) else { return nil }
    var port: Int32 = -1
    if let suffix, !suffix.isEmpty {
        guard suffix.allSatisfy(javaASCIIDigit),
              let parsed = Int32(String(decoding: suffix, as: UTF8.self)) else { return nil }
        port = parsed
    }
    return (String(decoding: host, as: UTF8.self), port)
}

private func javaSplitHost(_ address: JavaURIBytes) -> (JavaURIBytes, JavaURIBytes?)? {
    if address.first != 91 {
        let (host, port) = javaSplit(address, at: 58)
        return javaHostname(host) ? (host, port) : nil
    }
    guard let end = address.firstIndex(of: 93) else { return nil }
    let ipv6 = address[address.index(after: address.startIndex)..<end]
    guard javaIPv6(ipv6) else { return nil }
    let after = address.index(after: end)
    let tail = address[after...]
    guard tail.isEmpty || tail.first == 58 else { return nil }
    return (address[..<after], tail.isEmpty ? nil : tail.dropFirst())
}

private func javaHostname(_ input: JavaURIBytes) -> Bool {
    if javaIPv4(input) { return true }
    let name = input.last == 46 ? input.dropLast() : input
    let labels = name.split(separator: 46, omittingEmptySubsequences: false)
    guard let last = labels.last, labels.count == 1 || last.first.map(javaASCIIAlpha) == true else { return false }
    return labels.allSatisfy { label in
        label.first.map(javaASCIIAlnum) == true && label.last != 45 &&
        label.allSatisfy { javaASCIIAlnum($0) || $0 == 45 }
    }
}

private func javaIPv4(_ view: JavaURIBytes) -> Bool {
    let parts = view.split(separator: 46, omittingEmptySubsequences: false)
    return parts.count == 4 && parts.allSatisfy { part in
        guard !part.isEmpty, part.allSatisfy(javaASCIIDigit) else { return false }
        let digits = part.drop(while: { $0 == 48 })
        return digits.isEmpty || (digits.count <= 3 && UInt8(String(decoding: digits, as: UTF8.self)) != nil)
    }
}

private func javaIPv6(_ view: JavaURIBytes) -> Bool {
    let (address, scope) = javaSplit(view, at: 37)
    if let scope, scope.isEmpty || !scope.allSatisfy({ javaASCIIAlnum($0) || $0 == 95 || $0 == 46 }) {
        return false
    }
    let text = String(decoding: address, as: UTF8.self)
    let halves = text.components(separatedBy: "::")
    guard (1...2).contains(halves.count) else { return false }
    let left = halves[0][...]
    if halves.count == 1 { return javaIPv6Length(left, allowIPv4: true) == 8 }
    guard let n = javaIPv6Length(left, allowIPv4: false),
          let m = javaIPv6Length(halves[1][...], allowIPv4: true) else { return false }
    return n + m < 8
}

private func javaIPv6Length(_ text: Substring, allowIPv4: Bool) -> Int? {
    if text.isEmpty { return 0 }
    var groups = text.utf8.split(separator: 58, omittingEmptySubsequences: false)
    var size = groups.count
    if allowIPv4, let last = groups.last, javaIPv4(last) {
        groups.removeLast()
        size += 1
    }
    guard groups.allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy { javaHex(UInt32($0)) != nil } }) else {
        return nil
    }
    return size
}

func javaUrlDecode(_ s: String) -> String? {
    javaPercentDecode(s[...].utf8, plusIsSpace: true)
}

private func javaHex(_ digit: UInt32) -> UInt8? {
    switch digit {
    case 48...57: return UInt8(digit - 48)
    case 65...70: return UInt8(digit - 55)
    case 97...102: return UInt8(digit - 87)
    default: return nil
    }
}

private func javaPercentDecode(_ text: JavaURIBytes, plusIsSpace: Bool) -> String? {
    var cursor = text.startIndex
    var result: [UInt8] = []
    while cursor < text.endIndex {
        let byte = text[cursor]
        if byte == 37 {
            guard let bytes = javaEscapedBytes(text, cursor: &cursor) else { return nil }
            result += bytes
        } else {
            result.append(byte == 43 && plusIsSpace ? 32 : byte)
            cursor = text.index(after: cursor)
        }
    }
    return String(decoding: result, as: UTF8.self)
}

private func javaEscapedBytes(_ text: JavaURIBytes, cursor: inout String.Index) -> [UInt8]? {
    var bytes: [UInt8] = []
    while cursor < text.endIndex && text[cursor] == 37 {
        let hi = text.index(after: cursor)
        guard hi < text.endIndex else { return nil }
        let lo = text.index(after: hi)
        guard lo < text.endIndex, let a = javaHex(UInt32(text[hi])), let b = javaHex(UInt32(text[lo])) else {
            return nil
        }
        bytes.append(a * 16 + b)
        cursor = text.index(after: lo)
    }
    return Array(javaDecodedUTF8(bytes).utf8)
}

private func javaDecodedUTF8(_ bytes: [UInt8]) -> String {
    // Java consumes a UTF-8 encoding of a lone surrogate as one malformed unit.
    // Swift considers the lead and continuation bytes separate errors.
    var repaired: [UInt8] = []
    var i = 0
    while i < bytes.count {
        if bytes[i] == 0xED, i + 1 < bytes.count, (0xA0...0xBF).contains(bytes[i + 1]) {
            repaired += [0xEF, 0xBF, 0xBD]
            i += 2
            if i < bytes.count && (0x80...0xBF).contains(bytes[i]) { i += 1 }
        } else {
            repaired.append(bytes[i])
            i += 1
        }
    }
    return String(decoding: repaired, as: UTF8.self)
}


private enum JavaDateStyle: String {
    case full, long, medium, short

    var date: String {
        switch self {
        case .full: return "EEEE, MMMM d, y"
        case .long: return "MMMM d, y"
        case .medium: return "MMM d, y"
        case .short: return "M/d/yy"
        }
    }

    var time: String {
        switch self {
        case .full: return "h:mm:ss\u{202F}a zzzz"
        case .long: return "h:mm:ss\u{202F}a z"
        case .medium: return "h:mm:ss\u{202F}a"
        case .short: return "h:mm\u{202F}a"
        }
    }
}

private enum JavaDateToken {
    case literal(String)
    case field(Unicode.Scalar, Int)

    var numeric: Bool {
        guard case let .field(letter, width) = self else { return false }
        return letter == "M" ? width < 3 : "ydHhmsS".unicodeScalars.contains(letter)
    }
}

func javaDateFormat(seconds: Int64, kind: String, dateStyle: String?, timeStyle: String?,
                    pattern: String?, timeZone: String) -> String {
    let dateStyleValue = dateStyle.flatMap(JavaDateStyle.init(rawValue:))
    let date = dateStyleValue ?? .medium
    let time = timeStyle.flatMap(JavaDateStyle.init(rawValue:)) ?? dateStyleValue ?? .medium
    let format: String
    switch kind {
    case "date": format = pattern ?? (dateStyleValue == nil ? dateStyle : nil) ?? date.date
    case "time": format = time.time
    case "datetime": format = date.date + ", " + time.time
    default: return ""
    }
    guard let tokens = javaDateTokens(format) else { return "" }
    let instant = Date(timeIntervalSince1970: Double(seconds &* 1000) / 1000)
    let zone = javaTimeZone(timeZone)
    let formatted = JavaDateFields(instant: instant, zone: zone, zoneID: javaZoneNameID(timeZone))
    return tokens.map(formatted.render).joined()
}

private func javaDateTokens(_ pattern: String) -> [JavaDateToken]? {
    var input = pattern.unicodeScalars[...]
    var quoted = false
    var tokens: [JavaDateToken] = []
    var literal = ""
    while let c = input.popFirst() {
        if c == "'" {
            if input.first == "'" {
                input.removeFirst()
                literal.unicodeScalars.append("'")
            } else {
                quoted.toggle()
            }
        } else if !quoted, let byte = UInt8(exactly: c.value), javaASCIIAlpha(byte) {
            guard "yMdEaHhmsSzZX".unicodeScalars.contains(c) else { return nil }
            let rest = input.prefix(while: { $0 == c })
            let count = 1 + rest.count
            guard c != "X" || count <= 3 else { return nil }
            input = input[rest.endIndex...]
            if !literal.isEmpty {
                tokens.append(.literal(literal))
                literal = ""
            }
            tokens.append(.field(c, count))
        } else {
            literal.unicodeScalars.append(c)
        }
    }
    guard !quoted else { return nil }
    if !literal.isEmpty { tokens.append(.literal(literal)) }
    return tokens
}

private let javaMonths = [
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
]
private let javaWeekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
private let javaAMPM = ["AM", "PM"]
private let javaUS = Locale(identifier: "en_US")
private let javaUTC = TimeZone(secondsFromGMT: 0)!

private func javaCalendar(_ zone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = javaUS
    calendar.timeZone = zone
    return calendar
}

private func javaPadded(_ number: Int, width: Int) -> String {
    let s = String(number)
    return String(repeating: "0", count: max(0, width - s.count)) + s
}

private struct JavaDateFields {
    let civil: DateComponents
    let offset: Int
    let shortZone: String
    let longZone: String

    init(instant: Date, zone: TimeZone, zoneID: String) {
        offset = javaOffset(zone, at: instant)
        civil = javaCalendar(javaUTC).dateComponents(
            [.year, .month, .day, .weekday, .hour, .minute, .second], from: instant.addingTimeInterval(Double(offset)))
        let dst = zone.isDaylightSavingTime(for: instant)
        if zoneID.hasPrefix("GMT+") || zoneID.hasPrefix("GMT-") {
            shortZone = "GMT" + javaZoneOffset(offset, width: 3)
            longZone = shortZone
        } else if let names = javaZoneNames[zoneID] {
            shortZone = dst ? names.2 : names.0
            longZone = dst ? names.3 : names.1
        } else {
            shortZone = zone.localizedName(for: dst ? .shortDaylightSaving : .shortStandard, locale: javaUS)
                ?? "GMT" + javaZoneOffset(offset, width: 3)
            longZone = zone.localizedName(for: dst ? .daylightSaving : .standard, locale: javaUS) ?? shortZone
        }
    }

    func render(_ token: JavaDateToken) -> String {
        switch token {
        case let .literal(text): return text
        case let .field(c, count): return field(c, width: count)
        }
    }

    private func field(_ c: Unicode.Scalar, width: Int) -> String {
        let hour = civil.hour!
        switch c {
        case "M" where width >= 3: return javaDateName(javaMonths[civil.month! - 1], width: width)
        case "E": return javaDateName(javaWeekdays[civil.weekday! - 1], width: width)
        case "a": return javaAMPM[hour / 12]
        case "z": return width >= 4 ? longZone : shortZone
        case "Z": return javaZoneOffset(offset, width: 2)
        case "X": return offset == 0 ? "Z" : javaZoneOffset(offset, width: width)
        default: return javaPadded(number(c, width: width), width: width)
        }
    }

    private func number(_ c: Unicode.Scalar, width: Int) -> Int {
        switch c {
        case "y": return width == 2 ? civil.year! % 100 : civil.year!
        case "M": return civil.month!
        case "d": return civil.day!
        case "H": return civil.hour!
        case "h": return (civil.hour! + 11) % 12 + 1
        case "m": return civil.minute!
        case "s": return civil.second!
        default: return 0  // Inputs contain whole seconds, so 'S' always starts at zero.
        }
    }
}

private func javaDateName(_ full: String, width: Int) -> String {
    width >= 4 ? full : String(full.prefix(3))
}

private func javaZoneOffset(_ seconds: Int, width: Int) -> String {
    let sign = seconds < 0 ? "-" : "+"
    let hh = javaPadded(abs(seconds) / 3600, width: 2)
    if width == 1 { return sign + hh }
    let mm = javaPadded(abs(seconds) / 60 % 60, width: 2)
    return sign + hh + (width == 3 ? ":" : "") + mm
}

private let javaZoneNames: [String: (String, String, String, String)] = [
    "UTC": ("UTC", "Coordinated Universal Time", "UTC", "Coordinated Universal Time"),
    "GMT": ("GMT", "Greenwich Mean Time", "GMT", "Greenwich Mean Time"),
    "America/Los_Angeles": ("PST", "Pacific Standard Time", "PDT", "Pacific Daylight Time"),
    "Australia/Melbourne": ("AEST", "Australian Eastern Standard Time", "AEDT", "Australian Eastern Daylight Time"),
    "Asia/Kolkata": ("IST", "India Standard Time", "IST", "Kolkata Daylight Time"),
    "Asia/Jerusalem": ("IST", "Israel Standard Time", "IDT", "Israel Daylight Time"),
]
private let javaZoneAliases = ["Etc/UTC": "UTC", "Etc/GMT": "GMT", "Asia/Calcutta": "Asia/Kolkata", "US/Pacific": "America/Los_Angeles"]

private func javaZoneNameID(_ id: String) -> String {
    if let alias = javaZoneAliases[id] { return alias }
    if TimeZone(identifier: id) != nil { return id }
    if id.hasPrefix("GMT"), let offset = javaGMTOffset(id.dropFirst(3)), offset != 0 {
        return "GMT" + javaZoneOffset(offset, width: 3)
    }
    return "GMT"
}

private func javaTimeZone(_ id: String) -> TimeZone {
    if let zone = TimeZone(identifier: id) { return zone }
    if id.hasPrefix("GMT"), id.count > 3, let offset = javaGMTOffset(id.dropFirst(3)),
       let zone = TimeZone(secondsFromGMT: offset) { return zone }
    return javaUTC
}

private func javaGMTOffset(_ s: Substring) -> Int? {
    guard s.first == "+" || s.first == "-" else { return nil }
    guard let (hour, minute) = javaGMTHoursAndMinutes(s.dropFirst()),
          hour < 24, minute < 60 else { return nil }
    return (s.first == "-" ? -1 : 1) * (hour * 3600 + minute * 60)
}

private func javaGMTHoursAndMinutes(_ text: Substring) -> (Int, Int)? {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    if parts.count == 1, let number = javaUnsignedDateField(parts[0], width: 1...4) {
        return parts[0].count <= 2 ? (number, 0) : (number / 100, number % 100)
    }
    guard parts.count == 2,
          let hour = javaUnsignedDateField(parts[0], width: 1...2),
          let minute = javaUnsignedDateField(parts[1], width: 2...2) else { return nil }
    return (hour, minute)
}

private func javaUnsignedDateField(_ text: Substring, width: ClosedRange<Int>) -> Int? {
    guard width.contains(text.count), text.utf8.allSatisfy(javaASCIIDigit) else { return nil }
    return Int(text)
}

func javaParseTimestamp(_ text: String, pattern: String, timeZone: String) -> Int64? {
    guard let tokens = javaDateTokens(pattern) else { return nil }
    var parser = JavaDateParser(text: text, zoneID: timeZone)
    for (index, token) in tokens.enumerated() {
        let nextIsNumeric = index + 1 < tokens.count && tokens[index + 1].numeric
        guard parser.read(token, limitWidth: nextIsNumeric) else { return nil }
    }
    return parser.timestamp()
}

private struct JavaDateParser {
    var text: Substring.UnicodeScalarView
    var zone: TimeZone
    var zoneID: String
    var explicitOffset: Int?
    var fields: [Unicode.Scalar: Int] = [:]
    var twoDigitYear = false

    init(text: String, zoneID: String) {
        self.text = text[...].unicodeScalars
        self.zone = javaTimeZone(zoneID)
        self.zoneID = javaZoneNameID(zoneID)
    }

    mutating func read(_ token: JavaDateToken, limitWidth: Bool) -> Bool {
        if case let .literal(literal) = token {
            guard text.starts(with: literal.unicodeScalars) else { return false }
            text = text.dropFirst(literal.unicodeScalars.count)
            return true
        }
        guard case let .field(c, count) = token else { return false }
        let leadingSpace = text.prefix(while: { $0 == " " || $0 == "\t" }).count
        text = text.dropFirst(leadingSpace)
        return readField(c, width: count, limitWidth: limitWidth ? count - leadingSpace : nil)
    }

    private mutating func readField(_ c: Unicode.Scalar, width: Int, limitWidth: Int?) -> Bool {
        switch c {
        case "E": return readNamedField(c, names: javaWeekdays, short: true, firstValue: 1)
        case "a": return readNamedField(c, names: javaAMPM, short: false, firstValue: 0)
        case "M" where width >= 3: return readNamedField(c, names: javaMonths, short: true, firstValue: 1)
        case "X": return readISOZone(width)
        case "z", "Z": return readNamedZone()
        default: return readNumber(c, width: width, limitWidth: limitWidth)
        }
    }

    private mutating func readNamedField(_ field: Unicode.Scalar, names: [String],
                                         short: Bool, firstValue: Int) -> Bool {
        guard let number = readName(names, short: short) else { return false }
        fields[field] = firstValue + number
        return true
    }

    private mutating func readName(_ names: [String], short: Bool) -> Int? {
        let remaining = String(text)
        for shortForm in short ? [false, true] : [false] {
            for (index, name) in names.enumerated() {
                let candidate = shortForm ? String(name.prefix(3)) : name
                if let range = remaining.range(of: candidate, options: [.anchored, .caseInsensitive], locale: javaUS) {
                    text = text.dropFirst(remaining[..<range.upperBound].unicodeScalars.count)
                    return index
                }
            }
        }
        return nil
    }

    private mutating func readNumber(_ field: Unicode.Scalar, width: Int, limitWidth: Int?) -> Bool {
        let available = text.prefix(max(0, limitWidth ?? Int.max))
        let negative = available.first == "-"
        let start = negative ? available.dropFirst() : available
        let digits = start.prefix(while: { javaDateDigit($0) != nil })
        guard !digits.isEmpty else { return false }
        let magnitude = digits.reduce(0 as Int64) { value, digit in
            min(Int64(Int32.max) + 1, value * 10 + Int64(javaDateDigit(digit)!))
        }
        let value = Int(clamping: Int32(truncatingIfNeeded: negative ? -magnitude : magnitude))
        if field == "y" { twoDigitYear = width <= 2 && !negative && digits.count == 2 }
        fields[field] = value
        if field == "H" { fields["h"] = nil }
        if field == "h" { fields["H"] = nil }
        text = text.dropFirst(digits.count + (negative ? 1 : 0))
        return true
    }

    private mutating func readISOZone(_ width: Int) -> Bool {
        if text.first == "Z" {
            text.removeFirst()
            explicitOffset = 0
            return true
        }
        return readOffset(minutes: width != 1, colon: width == 3, variableHours: false)
    }

    private mutating func readOffset(minutes: Bool, colon: Bool, variableHours: Bool) -> Bool {
        guard let sign = text.popFirst(), sign == "+" || sign == "-",
              let hours = digits(max: 2, min: variableHours ? 1 : 2), hours < 24 else { return false }
        if colon && text.popFirst() != ":" { return false }
        let minute = minutes ? digits(max: 2, min: 2) : 0
        guard let minute, minute < 60 else { return false }
        explicitOffset = (sign == "-" ? -1 : 1) * (hours * 3600 + minute * 60)
        return true
    }

    private mutating func digits(max limit: Int, min: Int) -> Int? {
        let run = text.prefix(limit).prefix(while: { $0.value >= 48 && $0.value <= 57 })
        guard run.count >= min else { return nil }
        text = text[run.endIndex...]
        return Int(String(run))
    }

    private mutating func readNamedZone() -> Bool {
        if text.first == "+" || text.first == "-" {
            return readOffset(minutes: true, colon: false, variableHours: false)
        }
        if String(text.prefix(3)).uppercased() == "GMT" {
            text = text.dropFirst(3)
            if text.first == "+" || text.first == "-" {
                return readOffset(minutes: true, colon: true, variableHours: true)
            }
            explicitOffset = 0
            return true
        }
        for id in [zoneID] + javaZoneNames.keys.sorted() where readZoneName(id) { return true }
        return false
    }

    private mutating func readZoneName(_ id: String) -> Bool {
        guard let names = javaZoneNames[id] else { return false }
        let remaining = String(text)
        for (name, daylight) in [(names.1, false), (names.3, true), (names.0, false), (names.2, true)] {
            guard let match = remaining.range(of: name, options: [.anchored, .caseInsensitive], locale: javaUS) else {
                continue
            }
            zone = javaTimeZone(id)
            zoneID = id
            explicitOffset = nil
            if names.0 != names.2 || names.1 != names.3 {
                let standardDate = Date(timeIntervalSince1970: id == "Australia/Melbourne" ? 1593561600 : 1577836800)
                let standardOffset = zone.secondsFromGMT(for: standardDate)
                // Distinct short/long names set the daylight saving field, even if
                // the instant falls outside the corresponding daylight period.
                if name != names.0 || names.0 != names.2 {
                    explicitOffset = standardOffset + (daylight ? 3600 : 0)
                }
            }
            text = text.dropFirst(remaining[..<match.upperBound].unicodeScalars.count)
            return true
        }
        return false
    }

    func timestamp() -> Int64? {
        let calendar = javaCalendar(javaUTC)
        let windowStart = javaCalendar(zone).date(byAdding: .year, value: -80, to: Date())!
        let startYear = javaCalendar(zone).component(.year, from: windowStart)
        let y = fields["y"] ?? 1970
        var year = twoDigitYear ? startYear / 100 * 100 + y : y
        if twoDigitYear && year < startYear { year += 100 }
        guard var epoch = resolve(year, calendar: calendar) else { return nil }
        if twoDigitYear && year == startYear && epoch < windowStart.timeIntervalSince1970 {
            guard let corrected = resolve(year + 100, calendar: calendar) else { return nil }
            epoch = corrected
        }
        return Int64(exactly: epoch.rounded(.towardZero))
    }

    private func resolve(_ year: Int, calendar: Calendar) -> Double? {
        let hour = fields["H"] ?? javaClockHour()
        let civil = DateComponents(year: year, month: fields["M"] ?? 1, day: fields["d"] ?? 1,
            hour: hour, minute: fields["m"] ?? 0, second: fields["s"] ?? 0)
        guard var nominal = calendar.date(from: civil) else { return nil }
        if fields["d"] == nil, let weekday = fields["E"] {
            let difference = (weekday - calendar.component(.weekday, from: nominal) + 7) % 7
            nominal = nominal.addingTimeInterval(Double(difference) * 86400)
        }
        let offset = explicitOffset ?? javaLocalOffset(nominal, zone: zone)
        return nominal.timeIntervalSince1970 - Double(offset) + Double(fields["S"] ?? 0) / 1000
    }

    private func javaClockHour() -> Int {
        let clock = fields["h"] ?? 0
        return (clock == 12 ? 0 : clock) + (fields["a"] ?? 0) * 12
    }
}

private func javaDateDigit(_ digit: Unicode.Scalar) -> Int? {
    guard digit.value <= UInt16.max, digit.properties.generalCategory == .decimalNumber else { return nil }
    return digit.properties.numericValue.map { Int($0) }
}

private func javaLocalOffset(_ nominal: Date, zone: TimeZone) -> Int {
    let offsets = Set([-172800.0, 0, 172800].map {
        javaOffset(zone, at: nominal.addingTimeInterval($0))
    })
    // java.util.Calendar resolves overlaps to the later instant. In a gap it
    // uses the offset from before the transition, rolling the civil time forward.
    return offsets.filter { offset in
        javaOffset(zone, at: nominal.addingTimeInterval(-Double(offset))) == offset
    }.min() ?? offsets.min()!
}

private func javaOffset(_ zone: TimeZone, at instant: Date) -> Int {
    // java.util.TimeZone's historical transition table starts in 1900.
    if instant.timeIntervalSince1970 < -2208988800 {
        let now = Date()
        return zone.secondsFromGMT(for: now) - Int(zone.daylightSavingTimeOffset(for: now))
    }
    return zone.secondsFromGMT(for: instant)
}

func javaCurrencyFormat(code: String, digits: String) -> String? {
    guard javaCurrencyCodes.contains(code) else { return nil }
    let number = String(digits.unicodeScalars.filter { javaDateDigit($0) != nil })
    guard let value = Double(number.isEmpty ? "0" : number) else { return nil }
    let divisor = javaCurrencyDivisors[code] ?? 100
    let amount = value / divisor
    let symbol = javaCurrencySymbols[code] ?? code
    if amount.isInfinite { return symbol + "∞" }

    // Setting the Currency on Java's Locale.US NumberFormat leaves its
    // two display decimals in place, regardless of the currency's scale.
    let fixed = String(format: "%.2f", amount)
    let parts = fixed.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return nil }
    return symbol + javaGroupedDigits(parts[0]) + "." + parts[1]
}

private func javaGroupedDigits(_ digits: Substring) -> String {
    var grouped = ""
    for (offset, digit) in digits.reversed().enumerated() {
        if offset > 0 && offset.isMultiple(of: 3) { grouped.append(",") }
        grouped.append(digit)
    }
    return String(grouped.reversed())
}

// OpenJDK 25 Currency metadata for Locale.US. Currency codes and fraction
// digits come from Currency.getAvailableCurrencies and symbols from getSymbol.
private let javaCurrencyCodes = Set("""
    ADP AED AFA AFN ALL AMD ANG AOA ARS ATS AUD AWG AYM AZM AZN BAM BBD BDT BEF BGL BGN BHD BIF BMD BND
    BOB BOV BRL BSD BTN BWP BYB BYN BYR BZD CAD CDF CHE CHF CHW CLF CLP CNY COP COU CRC CSD CUC CUP CVE
    CYP CZK DEM DJF DKK DOP DZD EEK EGP ERN ESP ETB EUR FIM FJD FKP FRF GBP GEL GHC GHS GIP GMD GNF GRD
    GTQ GWP GYD HKD HNL HRK HTG HUF IDR IEP ILS INR IQD IRR ISK ITL JMD JOD JPY KES KGS KHR KMF KPW KRW
    KWD KYD KZT LAK LBP LKR LRD LSL LTL LUF LVL LYD MAD MDL MGA MGF MKD MMK MNT MOP MRO MRU MTL MUR MVR
    MWK MXN MXV MYR MZM MZN NAD NGN NIO NLG NOK NPR NZD OMR PAB PEN PGK PHP PKR PLN PTE PYG QAR ROL RON
    RSD RUB RUR RWF SAR SBD SCR SDD SDG SEK SGD SHP SIT SKK SLE SLL SOS SRD SRG SSP STD STN SVC SYP SZL
    THB TJS TMM TMT TND TOP TPE TRL TRY TTD TWD TZS UAH UGX USD USN USS UYI UYU UZS VEB VED VEF VES VND
    VUV WST XAD XAF XAG XAU XBA XBB XBC XBD XCD XCG XDR XFO XFU XOF XPD XPF XPT XSU XTS XUA XXX YER YUM
    ZAR ZMK ZMW ZWD ZWG ZWL ZWN ZWR
    """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

private let javaCurrencyDivisors: [String: Double] = {
    let groups: [(Double, String)] = [
        (1, "ADP BEF BIF BYB BYR CLP DJF ESP GNF GRD ISK ITL JPY KMF KRW LUF MGF PTE PYG ROL RWF TPE TRL UGX UYI VND VUV XAF XAG XAU XBA XBB XBC XBD XDR XFO XFU XOF XPD XPF XPT XSU XTS XUA XXX"),
        (1000, "BHD IQD JOD KWD LYD OMR TND"),
        (10000, "CLF"),
    ]
    return Dictionary(uniqueKeysWithValues: groups.flatMap { divisor, codes in
        codes.split(separator: " ").map { (String($0), divisor) }
    })
}()

private let javaCurrencySymbols = [
    "AUD": "A$",
    "BRL": "R$",
    "CAD": "CA$",
    "CNY": "CN¥",
    "EUR": "€",
    "GBP": "£",
    "HKD": "HK$",
    "ILS": "₪",
    "INR": "₹",
    "JPY": "¥",
    "KRW": "₩",
    "MXN": "MX$",
    "NZD": "NZ$",
    "PHP": "₱",
    "TWD": "NT$",
    "USD": "$",
    "VND": "₫",
    "XAF": "FCFA",
    "XCD": "EC$",
    "XCG": "Cg.",
    "XOF": "F CFA",
    "XPF": "CFPF",
    "XXX": "¤",
]
