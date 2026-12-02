import Foundation

// Port of bloks/Interpreter.kt: one frame per lambda call, lazy special forms, pure built-ins, the rest to the context.
// JVM exceptions inside a built-in become BloksException("<name>: <Class>: <message>"); the parity tests compare
// such messages up to the class name (the JVM's own message text is not reproduced).

extension Bloks {
    /// What the interpreter reads from the machine. Kotlin reads the clock, Math.random and the JVM default zone.
    public struct Environment {
        public var nowMillis: () -> Int64
        public var random: () -> Double
        public var timeZone: String
        public init(nowMillis: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                    random: @escaping () -> Double = { Double.random(in: 0..<1) },
                    timeZone: String = TimeZone.current.identifier) {
            self.nowMillis = nowMillis; self.random = random; self.timeZone = timeZone
        }
    }

    public final class Interpreter {
        private var frames: [RList] = []
        public var env: Environment
        public init(env: Environment = Environment()) { self.env = env }

        /// A top-level script with the given frame.
        public func run(_ expr: Expr, _ ctx: BloksContext, _ args: [RV] = []) throws -> RV {
            try framed(RList(args)) { try eval(expr, ctx) }
        }

        public func call(_ fn: RV, _ args: [RV]) throws -> RV {
            guard case .lambda(let f) = fn else { throw RuntimeError.bloks("not a function: \(Self.kind(fn))") }
            return try framed(RList((f.bound?.items ?? []) + args)) { try eval(f.body, f.ctx) }
        }

        private func framed<T>(_ frame: RList, _ block: () throws -> T) throws -> T {
            frames.append(frame)
            defer { frames.removeLast() }
            return try block()
        }

        var frame: RList { frames[frames.count - 1] }

        public func eval(_ e: Expr, _ ctx: BloksContext) throws -> RV {
            switch e {
            case .lit(let v): return RV(v)
            case .call(let fn, let args, let local):
                if let local {
                    let f = try ctx.script(local)
                    var values: [RV] = []
                    for a in args { values.append(try eval(a, ctx)) }
                    return try call(.lambda(f), values)
                }
                return try special(fn, args, ctx)
            }
        }

        /// How many times each built-in or special form completed since the last `drainCounts`, for the trace
        /// (Kotlin's `.also { counts.merge(name, 1, Int::plus) }`: extension calls return early and are not counted,
        /// a failed call is not counted, and counts go in completion order, which a Java HashMap's ties show).
        var counts = JavaHashMap()

        /// Kotlin `HashMap(counts).also { counts.clear() }`.
        public func drainCounts() -> [(key: String, value: Int)] {
            let copy = JavaHashMap(copying: counts)
            counts.clear()
            return copy.entries
        }

        private func special(_ fn: Int, _ a: [Expr], _ ctx: BloksContext) throws -> RV {
            var extensionCall = false
            let r = try specialForm(fn, a, ctx, &extensionCall)
            if !extensionCall { counts.increment(Functions.name(fn)) }
            return r
        }

        private func specialForm(_ fn: Int, _ a: [Expr], _ ctx: BloksContext, _ extensionCall: inout Bool) throws -> RV {
            func arg(_ i: Int) throws -> RV { i < a.count ? try eval(a[i], ctx) : .null }
            func raw(_ i: Int) throws -> Expr {
                guard i < a.count else { throw RuntimeError.java("IndexOutOfBoundsException") }
                return a[i]
            }
            let name = Functions.name(fn)
            switch name {
            case "bk.action.core.FuncConst": return .lambda(Lambda(body: try raw(0), bound: nil, ctx: ctx))
            case "bk.action.core.Apply":
                let f = try arg(0)
                var rest: [RV] = []
                for e in a.dropFirst() { rest.append(try eval(e, ctx)) }
                return try call(f, rest)
            case "bk.action.core.GetArg":
                let i = try Self.int(try arg(0))
                let f = frame.items
                return i >= 0 && Int(i) < f.count ? f[Int(i)] : .null
            case "bk.action.core.SetArg":
                let i = Int(try Self.int(try arg(0)))
                let v = try arg(1)
                let f = frame
                while f.items.count <= i { f.items.append(.null) }
                guard i >= 0 else { throw RuntimeError.java("IndexOutOfBoundsException") }
                f.items[i] = v
                return .null
            case "bk.action.core.TakeLast":
                var last = RV.null
                for x in a { last = try eval(x, ctx) }
                return last
            case "bk.action.core.If": return Self.truthy(try arg(0)) ? try arg(1) : try arg(2)
            case "bk.action.core.Coalesce":
                for x in a { let v = try eval(x, ctx); if !v.isNull { return v } }
                return .null
            case "bk.action.core.Pattern": return .pattern(PatternMark(try arg(0), body(try raw(1))))
            case "bk.action.core.Default": return .defaultMark(DefaultMark(body(try raw(0))))
            case "bk.action.core.Match":
                let value = try arg(0)
                if let l = try arg(1).list {
                    for case .pattern(let p) in l.items where Self.equal(p.value, value) { return try eval(p.body, ctx) }
                }
                guard case .defaultMark(let d) = try arg(2) else { throw RuntimeError.bloks("Match without default") }
                return try eval(d.body, ctx)
            case "bk.action.core.While":
                let cond = body(try raw(0))
                let loop = body(try raw(1))
                while Self.truthy(try eval(cond, ctx)) { _ = try eval(loop, ctx) }
                return .null
            case "bk.action.mins.ArgCount": return .int(Int32(frame.items.count))
            case "bk.action.bloks.debug.Breakpoint": return .null
            case "bk.action.i64.Const": return try arg(0).longValue.map(RV.long) ?? .null
            case "bk.action.i32.Const": return try arg(0).intValue.map(RV.int) ?? .null
            case "bk.action.f32.Const", "bk.action.f64.Const": return try arg(0).doubleValue.map(Self.norm) ?? .null
            case "bk.action.bool.Const": return .bool(Self.truthy(try arg(0)))
            default:
                var args: [RV] = []
                for e in a { args.append(try eval(e, ctx)) }
                guard let builtin = Self.builtins[name] else { extensionCall = true; return try ctx.callExtension(self, name, args) }
                do {
                    return try builtin(self, Args(args))
                } catch RuntimeError.java(let cls) {
                    throw RuntimeError.bloks("\(name): \(cls): ")
                }
            }
        }

        /// A Pattern's or Default's body is the FuncConst's own expression, run in the current frame.
        private func body(_ e: Expr) -> Expr {
            if case .call(let fn, let args, nil) = e, Functions.name(fn) == "bk.action.core.FuncConst", let first = args.first { return first }
            return e
        }
    }

    /// A built-in's evaluated arguments, with Kotlin's two ways to read them: `v[i]` (IndexOutOfBounds past the end)
    /// and `v.getOrNull(i)`.
    struct Args {
        let v: [RV]
        init(_ v: [RV]) { self.v = v }
        var count: Int { v.count }
        func at(_ i: Int) throws -> RV {
            guard i < v.count else { throw RuntimeError.java("IndexOutOfBoundsException") }
            return v[i]
        }
        func get(_ i: Int) -> RV { i < v.count ? v[i] : .null }
    }
}

// MARK: - Kotlin casts

extension Bloks.RV {
    /// `x as String` (null: NullPointerException, other: ClassCastException).
    func asString() throws -> String {
        if case .string(let s) = self { return s }
        throw Bloks.RuntimeError.java(isNull ? "NullPointerException" : "ClassCastException")
    }
    func asList() throws -> Bloks.RList {
        if case .list(let l) = self { return l }
        throw Bloks.RuntimeError.java(isNull ? "NullPointerException" : "ClassCastException")
    }
    func asMap() throws -> Bloks.RMap {
        if case .map(let m) = self { return m }
        throw Bloks.RuntimeError.java(isNull ? "NullPointerException" : "ClassCastException")
    }
    /// `x as Number`.
    func asNumber() throws -> Bloks.RV {
        if isNumber { return self }
        throw Bloks.RuntimeError.java(isNull ? "NullPointerException" : "ClassCastException")
    }
}

// MARK: - Value rules

extension Bloks.Interpreter {
    public typealias RV = Bloks.RV
    public typealias RuntimeError = Bloks.RuntimeError

    /// null, false, "", 0 and NaN are false; everything else, empty lists and maps included, is true.
    public static func truthy(_ x: RV) -> Bool {
        switch x {
        case .null: return false
        case .bool(let b): return b
        case .string(let s): return !s.isEmpty
        case .long(let l): return l != 0
        case .int(let i): return i != 0
        case .double(let d): return d != 0 && !d.isNaN
        default: return true
        }
    }

    /// Predicate results of Filter and friends: a number by its int value, or a Boolean.
    static func strict(_ x: RV) throws -> Bool {
        if case .bool(let b) = x { return b }
        if let i = x.intValue { return i != 0 }
        throw RuntimeError.bloks("predicate returned \(kind(x))")
    }

    static func identical(_ a: RV, _ b: RV) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.list(let x), .list(let y)): return x === y
        case (.map(let x), .map(let y)): return x === y
        case (.lambda(let x), .lambda(let y)): return x === y
        case (.ref(let x), .ref(let y)): return x === y
        case (.node(let x), .node(let y)): return x === y
        case (.script(let x), .script(let y)): return x === y
        case (.pattern(let x), .pattern(let y)): return x === y
        case (.defaultMark(let x), .defaultMark(let y)): return x === y
        case (.opaque(let x), .opaque(let y)): return x === y
        default: return false
        }
    }

    static func isNumOrBool(_ x: RV) -> Bool { if case .bool = x { return true }; return x.isNumber }

    /// Bloks equality: numbers and booleans by value, strings by content, containers and lambdas by identity.
    public static func equal(_ a: RV, _ b: RV) -> Bool {
        if a.isNull || b.isNull { return a.isNull && b.isNull }
        if case .bool(let x) = a, case .bool(let y) = b { return x == y }
        if case .long(let x) = a, case .long(let y) = b { return x == y }
        if isNumOrBool(a) && isNumOrBool(b) { return try! num(a) == num(b) }
        if a.string != nil || b.string != nil {
            guard let x = a.string, let y = b.string else { return false }
            return x.utf16.elementsEqual(y.utf16)
        }
        return identical(a, b)
    }

    /// JavaScript's `===` on Java values: a Boolean never equals a Number, NaN never equals anything.
    static func strictEqual(_ a: RV, _ b: RV) -> Bool {
        if a.isNull || b.isNull { return a.isNull && b.isNull }
        if case .bool(let x) = a { if case .bool(let y) = b { return x == y }; return false }
        if case .bool = b { return false }
        if let x = a.doubleValue, let y = b.doubleValue { return x == y }
        if let x = a.string, let y = b.string { return x.utf16.elementsEqual(y.utf16) }
        return identical(a, b)
    }

    /// Kotlin Double.compareTo: a total order (-0.0 < 0.0, NaN above everything and equal to itself).
    static func javaCompare(_ x: Double, _ y: Double) -> Int {
        if x < y { return -1 }
        if x > y { return 1 }
        let a = x.isNaN ? Int64(0x7ff8_0000_0000_0000) : Int64(bitPattern: x.bitPattern)
        let b = y.isNaN ? Int64(0x7ff8_0000_0000_0000) : Int64(bitPattern: y.bitPattern)
        return a == b ? 0 : (a < b ? -1 : 1)
    }

    public static func compare(_ a: RV, _ b: RV) throws -> Int {
        if case .long(let x) = a, case .long(let y) = b { return x < y ? -1 : (x > y ? 1 : 0) }
        if case .string(let x) = a, case .string(let y) = b { return kotlinCompare(x, y) }
        if isNumOrBool(a) && isNumOrBool(b) { return javaCompare(try num(a), try num(b)) }
        throw RuntimeError.bloks("cannot order \(kind(a)) and \(kind(b))")
    }

    public static func typeOf(_ x: RV) -> Int32 {
        switch x {
        case .null: return 0
        case .bool: return 1
        case .string: return 2
        case .long: return 3
        case .int, .double: return 4
        case .list: return 6
        case .map: return 7
        case .lambda: return 8
        default: return 5
        }
    }

    public static func num(_ x: RV) throws -> Double {
        if let d = x.doubleValue { return d }
        if case .bool(let b) = x { return b ? 1 : 0 }
        throw RuntimeError.bloks("not a number: \(kind(x))")
    }

    public static func int(_ x: RV) throws -> Int32 {
        guard let i = x.intValue else { throw RuntimeError.bloks("not an index: \(kind(x))") }
        return i
    }

    /// An index as the app checks it: a whole, non-negative number.
    static func index(_ x: RV) throws -> Int {
        guard let d = x.doubleValue else { throw RuntimeError.bloks("not an index: \(kind(x))") }
        if d < 0 || d != javaRint(d) { throw RuntimeError.bloks("\(javaDoubleToString(d)) is an invalid index") }
        return Int(javaD2I(d))
    }

    /// Java's `(int)` cast, as the app's bit operations use.
    static func toI32(_ x: RV) throws -> Int32 { javaD2I(try num(x)) }

    static func toI64(_ x: RV) throws -> Int64 {
        switch x {
        case .long(let l): return l
        case .bool(let b): return b ? 1 : 0
        case .int(let i): return Int64(i)
        case .double(let d): return javaD2L(d)
        default: throw RuntimeError.bloks("Cannot cast \(kind(x)) to i64")
        }
    }

    /// A double that is an exact int32 becomes an Int.
    public static func norm(_ d: Double) -> RV {
        if d == javaRint(d) && d >= -2147483648.0 && d <= 2147483647.0 && !(d == 0 && d.sign == .minus) { return .int(Int32(d)) }
        return .double(d)
    }

    /// Long arithmetic when both are integral and a Long is involved, as `num.Add` does; doubles otherwise.
    static func arith(_ a: RV, _ b: RV, _ d: (Double, Double) -> Double, _ l: (Int64, Int64) -> Int64) throws -> RV {
        func integral(_ x: RV) -> Int64? {
            switch x { case .int(let i): return Int64(i); case .long(let v): return v; default: return nil }
        }
        var hasLong = false
        if case .long = a { hasLong = true }
        if case .long = b { hasLong = true }
        if hasLong, let x = integral(a), let y = integral(b) {
            let r = l(x, y)
            if let i = Int32(exactly: r) { return .int(i) }
            return .long(r)
        }
        return norm(d(try num(a), try num(b)))
    }

    /// `num.Pow`: doubles in the int32 range, exact longs past it, doubles again on overflow.
    static func pow(_ a: RV, _ b: RV) throws -> RV {
        let d = Foundation.pow(try num(a), try num(b))
        func whole(_ x: RV) -> Bool {
            guard case .double(let v) = x else { return true }
            return v.isFinite && v == javaRint(v) && abs(v) < 9223372036854775807.0
        }
        func small(_ x: RV) -> Bool { let v = try! num(x); return v >= -2147483648.0 && v <= 2147483647.0 }
        if !whole(a) || !whole(b) || (small(a) && small(b) && abs(d) < 2147483648.0) { return norm(d) }
        let base = try toI64(a), exp = try toI64(b)
        if exp < 0 { return .double(Foundation.pow(Double(base), Double(exp))) }
        if base == 0 { return .long(exp == 0 ? 1 : 0) }
        if base == 1 { return .long(1) }
        if base == -1 { return .long(exp % 2 == 0 ? 1 : -1) }
        var r: Int64 = 1
        var i: Int64 = 0
        while i < exp {
            let (m, overflow) = r.multipliedReportingOverflow(by: base)
            if overflow { return .double(Foundation.pow(Double(base), Double(exp))) }
            r = m
            i += 1
        }
        return .long(r)
    }

    public static func valueOfNumber(_ x: RV) throws -> String {
        switch x {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .long(let l): return String(l)
        case .int(let i): return String(i)
        case .double(let d):
            if d == javaRint(d) && d >= -2147483648.0 && d <= 2147483647.0 { return String(javaD2I(d)) }
            var s = javaDoubleToString(d).replacingOccurrences(of: "E", with: "e")
            if let r = s.range(of: "e"), let next = s[r.upperBound...].first, next.isASCII, next.isNumber {
                s.replaceSubrange(r, with: "e+")
            }
            return s
        default: throw RuntimeError.bloks("ValueOfNumber of \(kind(x))")
        }
    }

    /// JavaScript's string conversion for Join.
    static func jsString(_ x: RV) -> String {
        switch x {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .int, .long, .double:
            let d = x.doubleValue!
            if d.isNaN { return "NaN" }
            if d == .infinity { return "Infinity" }
            if d == -.infinity { return "-Infinity" }
            if d == javaRint(d) && abs(d) < 9223372036854775807.0 { return String(javaD2L(d)) }
            return javaDoubleToString(d)
        case .list(let l): return l.items.map { $0.isNull ? "" : jsString($0) }.joined(separator: ",")
        default: return "[object Object]"
        }
    }

    static func isChild(_ x: RV) -> Bool {
        switch x {
        case .node: return true
        case .opaque(let o): return o.child
        default: return false
        }
    }

    public static func kind(_ x: RV) -> String {
        switch x {
        case .null: return "null"
        case .node(let n): return "node \(n.type)"
        case .bool: return "Boolean"
        case .int: return "Integer"
        case .long: return "Long"
        case .double: return "Double"
        case .string: return "String"
        case .list(let l): return l.cls.rawValue
        case .map(let m): return m.cls.rawValue
        case .lambda: return "Lambda"
        case .ref: return "Ref"
        case .script: return "Script"
        case .pattern: return "PatternMark"
        case .defaultMark: return "DefaultMark"
        case .opaque(let o): return o.kind
        }
    }

    /// Kotlin `toString()` of a value (`"$x"`). Objects without their own toString print `Class@` (the JVM adds a
    /// hash, which the parity tests drop).
    public static func javaToString(_ x: RV) -> String {
        var seen: [ObjectIdentifier] = []
        func go(_ x: RV) -> String {
            switch x {
            case .null: return "null"
            case .bool(let b): return b ? "true" : "false"
            case .int(let i): return String(i)
            case .long(let l): return String(l)
            case .double(let d): return javaDoubleToString(d)
            case .string(let s): return s
            case .list(let l):
                if seen.contains(ObjectIdentifier(l)) { return "(this Collection)" }
                seen.append(ObjectIdentifier(l)); defer { seen.removeLast() }
                return "[" + l.items.map { v in
                    if case .list(let inner) = v, inner === l { return "(this Collection)" }
                    return go(v)
                }.joined(separator: ", ") + "]"
            case .map(let m):
                if seen.contains(ObjectIdentifier(m)) { return "(this Map)" }
                seen.append(ObjectIdentifier(m)); defer { seen.removeLast() }
                return "{" + m.entries.map { k, v in
                    func side(_ s: RV) -> String { if case .map(let i) = s, i === m { return "(this Map)" }; return go(s) }
                    return side(k) + "=" + side(v)
                }.joined(separator: ", ") + "}"
            case .node(let n): return "Node(\(n.type))"
            case .script(let s): return "Script(\(s.source.utf16.count))"
            case .lambda: return "Lambda@"
            case .ref: return "Ref@"
            case .pattern: return "PatternMark@"
            case .defaultMark: return "DefaultMark@"
            case .opaque(let o): return o.kind + "@"
            }
        }
        return go(x)
    }

    /// Writes in place. An immutable container answers UnsupportedOperationException: skipped when `quiet`.
    static func put(_ container: RV, _ key: RV, _ value: RV, quiet: Bool) throws {
        switch container {
        case .list(let list):
            let i = try index(key)
            if i < list.items.count || i == list.items.count {
                guard list.mutable else {
                    if !quiet { throw RuntimeError.bloks("Tried to insert a value into an immutable container") }
                    return
                }
                if i < list.items.count { list.items[i] = value } else { list.items.append(value) }
            } else {
                throw RuntimeError.bloks("\(i) is an invalid index into an array of size \(list.items.count)")
            }
        case .map(let map):
            if javaHashRecurses(key) { throw RuntimeError.fatal("StackOverflowError") }
            guard map.mutable else {
                if !quiet { throw RuntimeError.bloks("Tried to insert a value into an immutable container") }
                return
            }
            map.set(key, value)
        default: throw RuntimeError.bloks("put into \(kind(container))")
        }
    }

    static func pandoWalk(_ v: Bloks.Args, require: Bool) throws -> RV {
        var cur = v.get(0)
        var path = ""
        for field in v.v.dropFirst() {
            path += "." + javaToString(field)
            if let m = cur.map, let x = m.get(field) { cur = x } else { cur = .null }
            if cur.isNull {
                if require { throw RuntimeError.bloks("BKPandoRequire: Got unexpected null at field \(path)") }
                return .null
            }
        }
        return cur
    }

    /// `mins.CallRuntime`: 2 to number, 6 a map (keys first, then values), 8 to int64, 10 substring, 17 a map (pairs).
    static func runtime(_ op: Int32, _ v: [RV]) throws -> RV {
        func get(_ i: Int) -> RV { i < v.count ? v[i] : .null }
        switch op {
        case 2:
            switch get(0) {
            case .bool(let b): return .int(b ? 1 : 0)
            case .int, .long, .double: return norm(get(0).doubleValue!)
            case .string(let s):
                if s.utf16.contains(where: { $0 == 0x78 || $0 < 0x20 }) { return .null }
                return kotlinToDouble(kotlinTrim(s)).map(norm) ?? .null
            default: return .null
            }
        case 6:
            if v.count % 2 != 0 { throw RuntimeError.bloks("odd map literal") }
            let n = v.count / 2
            let m = Bloks.RMap()
            for i in 0..<n { m.set(v[i], v[n + i]) }
            return .map(m)
        case 8:
            switch get(0) {
            case .bool(let b): return .long(b ? 1 : 0)
            case .int, .long, .double: return .long(javaD2L(get(0).doubleValue!))   // via toDouble(), Longs too
            case .string(let s): return kotlinParseInteger(kotlinTrim(s)).map(RV.long) ?? .null
            default: return .null
            }
        case 10:
            guard !v.isEmpty else { throw RuntimeError.java("IndexOutOfBoundsException") }
            let s = try v[0].asString().u16
            guard v.count > 1 else { throw RuntimeError.java("IndexOutOfBoundsException") }
            var off = try int(v[1])
            if off < 0 { off = Int32(truncatingIfNeeded: s.count) &+ off }
            let len = get(2).intValue ?? (Int32(truncatingIfNeeded: s.count) &- off)
            let end = off &+ len
            guard off >= 0, end >= off, Int(end) <= s.count else { throw RuntimeError.java("StringIndexOutOfBoundsException") }
            return .string(String(u16: s[Int(off)..<Int(end)]))
        case 17:
            let m = Bloks.RMap()
            var i = 0
            while i < v.count { m.set(v[i], get(i + 1)); i += 2 }
            return .map(m)
        default: throw RuntimeError.bloks("Unknown runtime function \(op)")
        }
    }
}
