import Foundation

// Runtime values of the Bloks interpreter (Interpreter.kt works on Kotlin `Any?`).
// Lists and maps are reference types: scripts share and mutate them, and `equal` compares them by identity.
// Each carries its JVM class, since mutability is a property of the class there (ArrayList vs the
// Collections.unmodifiable* / EMPTY_LIST / singletonList wrappers, which throw UnsupportedOperationException).

extension Bloks {
    public enum ListClass: String { case arrayList = "ArrayList", unmodifiable = "UnmodifiableRandomAccessList", empty = "EmptyList", singleton = "SingletonList" }
    public enum MapClass: String { case linkedHashMap = "LinkedHashMap", unmodifiable = "UnmodifiableMap" }

    public final class RList {
        public var items: [RV]
        public let cls: ListClass
        public init(_ items: [RV] = [], cls: ListClass = .arrayList) { self.items = items; self.cls = cls }
        public var mutable: Bool { cls == .arrayList }
        /// Collections.EMPTY_LIST: one shared instance.
        public static let EMPTY = RList([], cls: .empty)
    }

    /// LinkedHashMap: insertion order; putting an existing key keeps its place. Keys compare as Java `equals`.
    public final class RMap {
        public private(set) var keys: [RV] = []
        public private(set) var values: [RV] = []
        private var index: [JKey: Int] = [:]
        public let cls: MapClass
        public init(cls: MapClass = .linkedHashMap) { self.cls = cls }
        public var mutable: Bool { cls == .linkedHashMap }
        public var count: Int { keys.count }

        /// The Java hashCode each List/Map key had when it went in (scalar keys: unused, 0). Java's HashMap
        /// matches a key only when its stored hash equals the probe's hash and then `equals` holds, so a list
        /// key changed after it went in is no longer found, by itself or by its new content.
        private var hashes: [Int32] = []

        /// List and Map keys compare by content (Java's AbstractList/AbstractMap equals) behind the stored hash.
        private func find(_ k: RV) -> Int? {
            switch k {
            case .list, .map:
                let h = javaHashCode(k)
                return keys.indices.first { hashes[$0] == h && javaEquals(keys[$0], k) }
            default: return index[JKey(k)]
            }
        }
        private func reindex() {
            index = [:]
            for (j, key) in keys.enumerated() { switch key { case .list, .map: break; default: index[JKey(key)] = j } }
        }
        public func containsKey(_ k: RV) -> Bool { find(k) != nil }
        public func get(_ k: RV) -> RV? { find(k).map { values[$0] } }
        /// Without the mutability check (building a fresh map).
        public func set(_ k: RV, _ v: RV) {
            if let i = find(k) { values[i] = v; return }
            switch k { case .list, .map: hashes.append(javaHashCode(k)); default: index[JKey(k)] = keys.count; hashes.append(0) }
            keys.append(k); values.append(v)
        }
        @discardableResult public func remove(_ k: RV) -> RV? {
            guard let i = find(k) else { return nil }
            let old = values[i]
            keys.remove(at: i); values.remove(at: i); hashes.remove(at: i)
            reindex()
            return old
        }
        func removeAll() {
            keys.removeAll()
            values.removeAll()
            hashes.removeAll()
            index.removeAll()
        }

        public var entries: [(RV, RV)] { Array(zip(keys, values)) }
        /// `LinkedHashMap(map)` re-puts every entry, hashing each key as it is now (so keys changed since they
        /// went in are found again, and keys now equal merge). ImmutableClone wraps such a fresh copy too.
        public func copy(cls: MapClass = .linkedHashMap) -> RMap {
            let m = RMap(cls: cls)
            for (k, v) in zip(keys, values) { m.set(k, v) }
            return m
        }
    }

    /// A script function: its body, the args bound in front of a call's (a shared list, as Kotlin keeps it), and its context.
    public final class Lambda {
        public let body: Expr
        public let bound: RList?
        public let ctx: BloksContext
        public init(body: Expr, bound: RList?, ctx: BloksContext) { self.body = body; self.bound = bound; self.ctx = ctx }
    }

    /// `bk.action.ref.Make`: a mutable cell.
    public final class Ref {
        public var value: RV
        public init(_ value: RV) { self.value = value }
    }

    public final class PatternMark { let value: RV; let body: Expr; init(_ v: RV, _ b: Expr) { value = v; body = b } }
    public final class DefaultMark { let body: Expr; init(_ b: Expr) { body = b } }

    /// Something a script holds but does not look into (a session instance, a timer, an animation): `kind` is the
    /// Kotlin class's simple name; `child` marks what NormalizeChildren keeps (BloksSession.Instance).
    public final class Opaque {
        public let kind: String
        public let child: Bool
        public let object: AnyObject?
        public init(kind: String, child: Bool = false, object: AnyObject? = nil) { self.kind = kind; self.child = child; self.object = object }
    }

    public enum RV {
        case null
        case bool(Bool)
        case int(Int32)
        case long(Int64)
        case double(Double)
        case string(String)
        case list(RList)
        case map(RMap)
        case lambda(Lambda)
        case ref(Ref)
        case node(Node)
        case script(Script)
        case pattern(PatternMark)
        case defaultMark(DefaultMark)
        case opaque(Opaque)

        public var isNull: Bool { if case .null = self { return true }; return false }
        public var isNumber: Bool {
            switch self { case .int, .long, .double: return true; default: return false }
        }
        public var list: RList? { if case .list(let l) = self { return l }; return nil }
        public var map: RMap? { if case .map(let m) = self { return m }; return nil }
        public var string: String? { if case .string(let s) = self { return s }; return nil }
        public var lambda: Lambda? { if case .lambda(let f) = self { return f }; return nil }
        public var node: Node? { if case .node(let n) = self { return n }; return nil }
        /// `x.toDouble()` of a Kotlin Number.
        public var doubleValue: Double? {
            switch self { case .int(let i): return Double(i); case .long(let l): return Double(l); case .double(let d): return d; default: return nil }
        }
        /// `(x as Number).toInt()`: Long truncates to its low 32 bits, Double saturates (NaN is 0).
        public var intValue: Int32? {
            switch self { case .int(let i): return i; case .long(let l): return Int32(truncatingIfNeeded: l); case .double(let d): return javaD2I(d); default: return nil }
        }
        public var longValue: Int64? {
            switch self { case .int(let i): return Int64(i); case .long(let l): return l; case .double(let d): return javaD2L(d); default: return nil }
        }

        /// A payload value (stage 1 `Value`) as the interpreter sees it. Kotlin's Payload.convert builds ArrayList and
        /// LinkedHashMap, so payload containers are mutable.
        public init(_ v: Value) {
            switch v {
            case .null: self = .null
            case .string(let s): self = .string(s)
            case .script(let s): self = .script(s)
            case .bool(let b): self = .bool(b)
            case .int(let i): self = .int(i)
            case .long(let l): self = .long(l)
            case .double(let d): self = .double(d)
            case .list(let l): self = .list(RList(l.map(RV.init)))
            case .map(let m):
                let out = RMap()
                for (k, x) in m.entries { out.set(.string(k), RV(x)) }
                self = .map(out)
            case .node(let n): self = .node(n)
            }
        }
    }

    /// A Java `equals`/`hashCode` key: numbers by boxed type and value (Double by its bits, NaN canonical),
    /// strings by UTF-16 content, everything else by identity. (Java compares List and Map keys by content; Bloks
    /// keys are strings and numbers.)
    struct JKey: Hashable {
        enum K: Hashable { case null, bool(Bool), int(Int32), long(Int64), double(UInt64), string([UInt16]), object(ObjectIdentifier) }
        let k: K
        init(_ v: RV) {
            switch v {
            case .null: k = .null
            case .bool(let b): k = .bool(b)
            case .int(let i): k = .int(i)
            case .long(let l): k = .long(l)
            case .double(let d): k = .double(d.isNaN ? 0x7ff8_0000_0000_0000 : d.bitPattern)
            case .string(let s): k = .string(Array(s.utf16))
            case .list(let x): k = .object(ObjectIdentifier(x))
            case .map(let x): k = .object(ObjectIdentifier(x))
            case .lambda(let x): k = .object(ObjectIdentifier(x))
            case .ref(let x): k = .object(ObjectIdentifier(x))
            case .node(let x): k = .object(ObjectIdentifier(x))
            case .script(let x): k = .object(ObjectIdentifier(x))
            case .pattern(let x): k = .object(ObjectIdentifier(x))
            case .defaultMark(let x): k = .object(ObjectIdentifier(x))
            case .opaque(let x): k = .object(ObjectIdentifier(x))
            }
        }
    }

    /// What escapes a script: a BloksException (`.bloks`), or a JVM exception thrown outside a built-in's guard
    /// (`.java`, by simple class name).
    public enum RuntimeError: Error, Equatable, CustomStringConvertible {
        case bloks(String)
        case java(String)
        /// A JVM Error (StackOverflowError): built-in guards catch Exception only, so it is never wrapped.
        case fatal(String)
        public var description: String {
            switch self { case .bloks(let m): return m; case .java(let c), .fatal(let c): return "!" + c }
        }
    }
}

/// Where a script resolves its `#id` scripts and sends everything that is not a pure built-in (Kotlin `Ctx`).
public protocol BloksContext: AnyObject {
    func script(_ id: String) throws -> Bloks.Lambda
    func callExtension(_ interpreter: Bloks.Interpreter, _ name: String, _ args: [Bloks.RV]) throws -> Bloks.RV
}

/// Java `hashCode` of a value as Interpreter.kt holds it: Integer, Long, Double (canonical NaN), Boolean,
/// String (UTF-16), AbstractList (31·h + e), AbstractMap (sum of key ^ value). Other objects hash by identity,
/// which is stable within a run, as the JVM's is. Callers check `javaHashRecurses` first.
func javaHashCode(_ v: Bloks.RV, depth: Int = 0) -> Int32 {
    if depth > 256 { return 0 }
    switch v {
    case .null: return 0
    case .bool(let b): return b ? 1231 : 1237
    case .int(let i): return i
    case .long(let l): return Int32(truncatingIfNeeded: l ^ Int64(bitPattern: UInt64(bitPattern: l) >> 32))
    case .double(let d):
        let bits = d.isNaN ? UInt64(0x7ff8_0000_0000_0000) : d.bitPattern
        return Int32(truncatingIfNeeded: bits ^ (bits >> 32))
    case .string(let s):
        var h: Int32 = 0
        for c in s.utf16 { h = h &* 31 &+ Int32(c) }
        return h
    case .list(let l):
        var h: Int32 = 1
        for e in l.items { h = h &* 31 &+ javaHashCode(e, depth: depth + 1) }
        return h
    case .map(let m):
        var h: Int32 = 0
        for (k, x) in zip(m.keys, m.values) { h = h &+ (javaHashCode(k, depth: depth + 1) ^ javaHashCode(x, depth: depth + 1)) }
        return h
    default:
        return Int32(truncatingIfNeeded: Bloks.JKey(v).hashValue)
    }
}

/// Whether hashing this key would recurse forever on the JVM (a list or map that contains itself).
func javaHashRecurses(_ k: Bloks.RV) -> Bool {
    func reaches(_ x: Bloks.RV, _ path: [ObjectIdentifier]) -> Bool {
        let id: ObjectIdentifier
        let children: [Bloks.RV]
        switch x {
        case .list(let l): id = ObjectIdentifier(l); children = l.items
        case .map(let m): id = ObjectIdentifier(m); children = m.keys + m.values
        default: return false
        }
        if path.contains(id) { return true }
        return children.contains { reaches($0, path + [id]) }
    }
    return reaches(k, [])
}

/// Java `a.equals(b)` on runtime values: boxed numbers by type and value (Double by bits), strings by content,
/// lists and maps by content, everything else by identity.
func javaEquals(_ a: Bloks.RV, _ b: Bloks.RV, depth: Int = 0) -> Bool {
    if depth > 64 { return false }
    switch (a, b) {
    case (.list(let x), .list(let y)):
        if x === y { return true }
        return x.items.count == y.items.count && zip(x.items, y.items).allSatisfy { javaEquals($0, $1, depth: depth + 1) }
    case (.map(let x), .map(let y)):
        if x === y { return true }
        guard x.count == y.count else { return false }
        for (k, v) in x.entries {
            guard let w = y.get(k) else { return false }
            if !javaEquals(v, w, depth: depth + 1) { return false }
        }
        return true
    case (.list, _), (.map, _), (_, .list), (_, .map): return false
    default: return Bloks.JKey(a) == Bloks.JKey(b)
    }
}

/// Java's `(int)` of a double: truncates toward zero, saturates, NaN is 0.
func javaD2I(_ d: Double) -> Int32 {
    if d.isNaN { return 0 }
    if d >= 2147483647.0 { return .max }
    if d <= -2147483648.0 { return .min }
    return Int32(d.rounded(.towardZero))
}

/// Java's `(long)` of a double.
func javaD2L(_ d: Double) -> Int64 {
    if d.isNaN { return 0 }
    if d >= 9223372036854775807.0 { return .max }
    if d <= -9223372036854775808.0 { return .min }
    return Int64(d.rounded(.towardZero))
}

/// Math.rint.
@inline(__always) func javaRint(_ d: Double) -> Double { d.rounded(.toNearestOrEven) }

/// Strings by UTF-16 unit, as Kotlin sees them.
extension String {
    var u16: [UInt16] { Array(utf16) }
    init(u16 units: ArraySlice<UInt16>) { self = String(decoding: units, as: UTF16.self) }
    init(u16 units: [UInt16]) { self = String(decoding: units, as: UTF16.self) }
}

/// Java String.indexOf(str, from).
func javaIndexOf(_ s: [UInt16], _ t: [UInt16], from: Int) -> Int {
    let start = max(from, 0)
    if start >= s.count { return t.isEmpty ? s.count : -1 }
    if t.isEmpty { return start }
    guard t.count <= s.count else { return -1 }
    var i = start
    while i + t.count <= s.count {
        if s[i] == t[0] {
            var j = 1
            while j < t.count, s[i + j] == t[j] { j += 1 }
            if j == t.count { return i }
        }
        i += 1
    }
    return -1
}

/// Java String.lastIndexOf(str, from).
func javaLastIndexOf(_ s: [UInt16], _ t: [UInt16], from: Int) -> Int {
    let rightmost = s.count - t.count
    var i = min(from, rightmost)
    if i < 0 { return -1 }
    if t.isEmpty { return i }
    while i >= 0 {
        var j = 0
        while j < t.count, s[i + j] == t[j] { j += 1 }
        if j == t.count { return i }
        i -= 1
    }
    return -1
}

/// Kotlin String.replace(old, new) (literal; an empty `old` matches between every unit and at both ends).
func kotlinReplace(_ s: String, _ old: String, _ new: String) -> String {
    let u = s.u16, o = old.u16, n = new.u16
    var occurrence = javaIndexOf(u, o, from: 0)
    if occurrence < 0 { return s }
    let step = max(o.count, 1)
    var out: [UInt16] = []
    var i = 0
    repeat {
        out += u[i..<occurrence]
        out += n
        i = occurrence + o.count
        if occurrence >= u.count { break }
        occurrence = javaIndexOf(u, o, from: occurrence + step)
    } while occurrence > 0
    if i < u.count { out += u[i...] }
    return String(u16: out)
}

/// Kotlin String.replaceFirst(old, new) (literal).
func kotlinReplaceFirst(_ s: String, _ old: String, _ new: String) -> String {
    let u = s.u16, o = old.u16
    let i = javaIndexOf(u, o, from: 0)
    if i < 0 { return s }
    return String(u16: Array(u[..<i]) + new.u16 + Array(u[(i + o.count)...]))
}

/// Kotlin String.split(delimiter) for one string delimiter, keeping trailing empty parts.
func kotlinSplit(_ s: String, _ d: String) -> [String] {
    let u = s.u16, t = d.u16
    if t.isEmpty {
        // rangesDelimitedBy with an empty delimiter: an empty match at every index.
        return [""] + u.map { String(u16: [$0]) } + [""]
    }
    var out: [String] = []
    var start = 0
    var i = javaIndexOf(u, t, from: 0)
    while i >= 0 {
        out.append(String(u16: u[start..<i]))
        start = i + t.count
        i = javaIndexOf(u, t, from: start)
    }
    out.append(String(u16: u[start...]))
    return out
}

/// Kotlin `trim { predicate }` over UTF-16 units.
func kotlinTrim(_ s: String, _ drop: (UInt16) -> Bool) -> String {
    let u = s.u16
    var a = 0, b = u.count
    while a < b, drop(u[a]) { a += 1 }
    while b > a, drop(u[b - 1]) { b -= 1 }
    return String(u16: u[a..<b])
}
