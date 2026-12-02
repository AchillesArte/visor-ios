import Foundation

// Kotlin and kotlinx text-to-number rules that core/identity leans on (Lispy atoms, payload literals, attribute ids).
// Each one works on UTF-16 units, as a Kotlin String does. Checked against the real Kotlin in identity_vectors.json ("prim").

/// Java's `Character.digit(char, radix)` on one UTF-16 unit: any Unicode decimal digit, and the Latin letters
/// (ASCII and full-width) for radix > 10. A surrogate is never a digit.
func javaDigit(_ u: UInt16, radix: Int) -> Int? {
    guard let s = Unicode.Scalar(u) else { return nil }
    var d: Int?
    if s.properties.generalCategory == .decimalNumber, let v = s.properties.numericValue {
        d = Int(v)
    } else {
        switch u {
        case 0x41...0x5A: d = Int(u) - 0x41 + 10
        case 0x61...0x7A: d = Int(u) - 0x61 + 10
        case 0xFF21...0xFF3A: d = Int(u) - 0xFF21 + 10
        case 0xFF41...0xFF5A: d = Int(u) - 0xFF41 + 10
        default: d = nil
        }
    }
    guard let x = d, x < radix else { return nil }
    return x
}

/// Kotlin's `String.toLongOrNull(radix)` / `toIntOrNull(radix)`: one optional sign (only when the first char is
/// below '0'), then `Character.digit` digits; null when the value leaves [min, max].
func kotlinParseInteger(_ s: String, radix: Int = 10, min: Int64 = .min, max: Int64 = .max) -> Int64? {
    let u = Array(s.utf16)
    guard !u.isEmpty else { return nil }
    var start = 0
    var negative = false
    if u[0] < 0x30 {
        guard u.count > 1 else { return nil }
        start = 1
        if u[0] == 0x2D { negative = true } else if u[0] != 0x2B { return nil }
    }
    let limit = negative ? min : -max
    var result: Int64 = 0   // accumulated negatively, as Kotlin does
    for i in start..<u.count {
        guard let d = javaDigit(u[i], radix: radix) else { return nil }
        let (m, o1) = result.multipliedReportingOverflow(by: Int64(radix))
        let (r, o2) = m.subtractingReportingOverflow(Int64(d))
        if o1 || o2 || r < limit { return nil }
        result = r
    }
    return negative ? result : -result
}

/// Kotlin's `String.toIntOrNull(radix)`.
func kotlinToInt(_ s: String, radix: Int = 10) -> Int32? {
    kotlinParseInteger(s, radix: radix, min: Int64(Int32.min), max: Int64(Int32.max)).map { Int32($0) }
}

/// kotlinx's `JsonPrimitive.booleanOrNull`: "true" or "false", ignoring case.
func kotlinxBoolean(_ content: String) -> Bool? {
    if kotlinEqualsIgnoreCase(content, "true") { return true }
    if kotlinEqualsIgnoreCase(content, "false") { return false }
    return nil
}

/// Kotlin's `String.equals(other, ignoreCase = true)`, unit by unit: equal, or equal upper-cased, or equal
/// lower-cased after upper-casing.
func kotlinEqualsIgnoreCase(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf16), y = Array(b.utf16)
    guard x.count == y.count else { return false }
    func upper(_ u: UInt16) -> UInt16 { caseMap(u) { $0.uppercaseMapping } }
    func lower(_ u: UInt16) -> UInt16 { caseMap(u) { $0.lowercaseMapping } }
    for (p, q) in zip(x, y) where p != q {
        let pu = upper(p), qu = upper(q)
        if pu != qu && lower(pu) != lower(qu) { return false }
    }
    return true
}

/// Java's `Character.toUpperCase(char)`-style simple mapping: a one-unit result, else the unit unchanged.
private func caseMap(_ u: UInt16, _ f: (Unicode.Scalar.Properties) -> String) -> UInt16 {
    guard let s = Unicode.Scalar(u) else { return u }
    let m = Array(f(s.properties).utf16)
    return m.count == 1 ? m[0] : u
}

/// kotlinx's `JsonPrimitive.longOrNull` (its numeric-literal lexer over the whole content): an optional leading '-',
/// ASCII digits, then an optional exponent that must leave a whole number. The mantissa wraps as a Kotlin Long does.
/// JSON whitespace around the literal is skipped (Identity2Vectors: " 190" and "190 " read as 190).
func kotlinxLong(_ content: String) -> Int64? {
    // The lexer skips JSON whitespace before the literal, and after it (looking for the end).
    var t = Array(content.utf16)[...]
    func space(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
    while let f = t.first, space(f) { t = t.dropFirst() }
    while let l = t.last, space(l) { t = t.dropLast() }
    let u = Array(t)
    var accumulator: Int64 = 0
    var exponent: Int64 = 0
    var negative = false, exponentPositive = false, hasExponent = false
    var i = 0
    while i < u.count {
        let c = u[i]
        if (c == 0x65 || c == 0x45) && !hasExponent {           // e E
            if i == 0 { return nil }
            exponentPositive = true; hasExponent = true; i += 1; continue
        }
        if c == 0x2D && hasExponent {                            // -
            if i == 0 { return nil }
            exponentPositive = false; i += 1; continue
        }
        if c == 0x2B && hasExponent {                            // +
            if i == 0 { return nil }
            exponentPositive = true; i += 1; continue
        }
        if c == 0x2D {
            if i != 0 { return nil }
            negative = true; i += 1; continue
        }
        if KJson.tokenClass(c) != .other { return nil }          // the literal ends early: not the whole content
        i += 1
        let digit = Int64(c) - 0x30
        guard (0...9).contains(digit) else { return nil }
        if hasExponent { exponent = exponent &* 10 &+ digit; continue }
        accumulator = accumulator &* 10 &- digit
        if accumulator > 0 { return nil }
    }
    if u.isEmpty || (negative && u.count == 1) { return nil }
    if hasExponent {
        let d = Double(accumulator) * pow(10.0, exponentPositive ? Double(exponent) : -Double(exponent))
        if d > 9.223372036854775807e18 || d < -9.223372036854775808e18 { return nil }
        if d.rounded(.down) != d { return nil }
        accumulator = d >= 9.223372036854775807e18 ? .max : Int64(d)
    }
    if negative { return accumulator }
    return accumulator == .min ? nil : -accumulator
}

/// A Double as Kotlin's `java.lang.Long.toHexString(doubleToRawLongBits(d))`.
func javaDoubleBitsHex(_ d: Double) -> String { String(d.bitPattern, radix: 16) }
