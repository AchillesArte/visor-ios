import Foundation

// Small stand-ins for the JVM collections and parsers core/settings leans on, where their order or edge cases reach
// the bytes sent to the glasses.

/// Kotlin's LinkedHashMap: iteration in first-insertion order; putting an existing key keeps its place.
public struct KMap<V> {
    public private(set) var keys: [String] = []
    private var values: [String: V] = [:]

    public init() {}
    public init(_ pairs: [(String, V)]) { for (k, v) in pairs { self[k] = v } }

    public subscript(key: String) -> V? {
        get { values[key] }
        set {
            if let v = newValue {
                if values.updateValue(v, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public var entries: [(key: String, value: V)] { keys.map { ($0, values[$0]!) } }
    public var count: Int { keys.count }
    public var isEmpty: Bool { keys.isEmpty }

    /// Kotlin's `map + (key to value)`.
    public func plus(_ key: String, _ value: V) -> KMap { var m = self; m[key] = value; return m }

    /// Kotlin's `map + other`.
    public func plus(_ other: KMap) -> KMap { var m = self; for (k, v) in other.entries { m[k] = v }; return m }

    public func mapValues<T>(_ f: (String, V) throws -> T) rethrows -> KMap<T> {
        var m = KMap<T>(); for (k, v) in entries { m[k] = try f(k, v) }; return m
    }
}

extension KMap: Equatable where V: Equatable {
    public static func == (a: KMap, b: KMap) -> Bool { a.keys == b.keys && a.values == b.values }
}

/// Java's `String.hashCode()`: over UTF-16 units, wrapping.
func javaHash(_ s: String) -> Int32 {
    var h: Int32 = 0
    for u in s.utf16 { h = h &* 31 &+ Int32(u) }
    return h
}

/// java.util.HashMap<String, V>'s iteration order: by bucket under the table's current size, then by insertion
/// within a bucket. The table starts at 16, doubles once the size passes three quarters of it, and never shrinks.
/// (Bins of eight or more turn into trees, whose order differs; settings never put that many keys in one bin.)
public struct JHashMap<V> {
    private var entries: [String: (seq: Int, value: V)] = [:]
    private var seq = 0
    private var capacity = 16

    public init() {}

    public subscript(key: String) -> V? {
        get { entries[key]?.value }
        set {
            if let v = newValue {
                if let e = entries[key] { entries[key] = (e.seq, v); return }
                seq += 1
                entries[key] = (seq, v)
                if entries.count > capacity * 3 / 4 { capacity *= 2 }
            } else {
                entries.removeValue(forKey: key)
            }
        }
    }

    public var keys: [String] {
        let mask = Int32(capacity - 1)
        func bucket(_ k: String) -> Int32 { let h = javaHash(k); return (h ^ Int32(bitPattern: UInt32(bitPattern: h) >> 16)) & mask }
        return entries.keys.sorted { a, b in
            let ba = bucket(a), bb = bucket(b)
            return ba != bb ? ba < bb : entries[a]!.seq < entries[b]!.seq
        }
    }
    public var ordered: [(key: String, value: V)] { keys.map { ($0, entries[$0]!.value) } }
    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
}

/// Kotlin's `String.toLongOrNull()`: an optional sign, then decimal digits (any Unicode decimal digit, as Java's
/// `Character.digit` takes), null on overflow.
func kotlinToLong(_ s: String) -> Int64? { kotlinParseInteger(s) }   // Identity/KotlinText.swift: over UTF-16 units

/// Kotlin's `String.toDoubleOrNull()` on the JVM: Java's `Double.valueOf` grammar (leading and trailing chars up to
/// ' ' ignored, "NaN", "Infinity", decimal with exponent, an f/F/d/D suffix, hex with a binary exponent).
func kotlinToDouble(_ s: String) -> Double? {
    var u = Array(s.utf16)
    while let f = u.first, f <= 0x20 { u.removeFirst() }
    while let l = u.last, l <= 0x20 { u.removeLast() }
    guard !u.isEmpty else { return nil }
    var t = String(decoding: u, as: UTF16.self)
    var sign = ""
    if t.hasPrefix("+") || t.hasPrefix("-") { sign = String(t.removeFirst()) }
    if t == "NaN" { return Double.nan }
    if t == "Infinity" { return sign == "-" ? -Double.infinity : Double.infinity }
    if let l = t.last, "fFdD".contains(l) { t.removeLast() }
    let chars = Array(t)
    func digits(_ i: inout Int, hex: Bool) -> Int {
        let start = i
        while i < chars.count, hex ? chars[i].isHexDigit && chars[i].isASCII : ("0"..."9").contains(chars[i]) { i += 1 }
        return i - start
    }
    var i = 0
    if chars.count > 1, chars[0] == "0", chars[1] == "x" || chars[1] == "X" {
        i = 2
        let a = digits(&i, hex: true)
        var b = 0
        if i < chars.count, chars[i] == "." { i += 1; b = digits(&i, hex: true) }
        guard a + b > 0, i < chars.count, chars[i] == "p" || chars[i] == "P" else { return nil }
        i += 1
        if i < chars.count, chars[i] == "+" || chars[i] == "-" { i += 1 }
        guard digits(&i, hex: false) > 0, i == chars.count else { return nil }
        return Double(sign + "0x" + t.dropFirst(2))   // Swift reads only a lower-case "0x"; Java takes "0X" too
    }
    let a = digits(&i, hex: false)
    var b = 0
    if i < chars.count, chars[i] == "." { i += 1; b = digits(&i, hex: false) }
    guard a + b > 0 else { return nil }
    if i < chars.count, chars[i] == "e" || chars[i] == "E" {
        i += 1
        if i < chars.count, chars[i] == "+" || chars[i] == "-" { i += 1 }
        guard digits(&i, hex: false) > 0 else { return nil }
    }
    guard i == chars.count else { return nil }
    var text = t
    if text.hasPrefix(".") { text = "0" + text }
    if text.hasSuffix(".") { text += "0" }
    text = text.replacingOccurrences(of: ".e", with: ".0e").replacingOccurrences(of: ".E", with: ".0E")
    return Double(sign + text)
}
