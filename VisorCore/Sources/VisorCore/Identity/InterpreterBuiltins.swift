import Foundation

// Interpreter.kt BUILTINS, in the same order. `v.at(i)` is Kotlin `v[i]`, `v.get(i)` is `v.getOrNull(i)`.

extension Bloks.Interpreter {
    typealias Builtin = (Bloks.Interpreter, Bloks.Args) throws -> RV
    typealias RList = Bloks.RList
    typealias RMap = Bloks.RMap

    static let builtins: [String: Builtin] = {
        var t: [String: Builtin] = [:]
        func on(_ names: String..., f: @escaping Builtin) { for n in names { t[n] = f } }
        func callInt(_ i: Int) -> RV { .int(Int32(truncatingIfNeeded: i)) }

        // ---- Arrays ----
        on("bk.action.array.Make") { _, v in .list(RList(v.v)) }
        on("bk.action.array.Get") { _, v in
            switch v.get(0) {
            case .list(let c):
                let i = try int(v.get(1))
                guard i >= 0, Int(i) < c.items.count else { throw RuntimeError.bloks("index \(javaToString(v.get(1))) out of \(c.items.count)") }
                return c.items[Int(i)]
            case .map(let c):
                guard let x = c.get(v.get(1)) else { throw RuntimeError.bloks("key not found: \(javaToString(v.get(1)))") }
                return x
            case .string(let c):
                let u = c.u16, i = try int(v.get(1))
                guard i >= 0, Int(i) < u.count else { throw RuntimeError.java("StringIndexOutOfBoundsException") }
                return .int(Int32(u[Int(i)]))
            default: throw RuntimeError.bloks("array.Get on \(kind(v.get(0)))")
            }
        }
        on("bk.action.array.Length", "bk.action.string.Length") { _, v in
            switch v.get(0) {
            case .string(let s): return callInt(s.utf16.count)
            case .list(let l): return callInt(l.items.count)
            case .map(let m): return callInt(m.count)
            default: throw RuntimeError.bloks("length of \(kind(v.get(0)))")
            }
        }
        on("bk.action.array.Map") { me, v in
            guard let list = v.get(0).list else { return .list(RList.EMPTY) }
            var out: [RV] = []
            for (i, x) in list.items.enumerated() { out.append(try me.call(v.get(1), [callInt(i), x])) }
            return .list(RList(out))
        }
        on("bk.action.array.Filter") { me, v in
            var out: [RV] = []
            for x in v.get(0).list?.items ?? [] where try strict(try me.call(v.get(1), [x])) { out.append(x) }
            return .list(RList(out))
        }
        on("bk.action.array.FindIndex") { me, v in
            for (i, x) in (v.get(0).list?.items ?? []).enumerated() where try strict(try me.call(v.get(1), [x])) { return callInt(i) }
            return .int(-1)
        }
        on("bk.action.array.Reduce") { me, v in
            var acc = v.get(2)
            for (i, x) in (v.get(0).list?.items ?? []).enumerated() { acc = try me.call(v.get(1), [acc, x, callInt(i)]) }
            return acc
        }
        on("bk.action.array.Concat") { _, v in .list(RList(v.v.flatMap { $0.list?.items ?? [] })) }
        on("bk.action.array.Append") { _, v in .list(RList((v.get(0).list?.items ?? []) + [v.get(1)])) }
        on("bk.action.array.Slice") { _, v in
            let l = try v.at(0).asList()
            guard v.count > 1, let from = v.v[1].intValue else { return .null }
            let to = v.get(2).intValue.map(Int.init) ?? l.items.count
            guard from >= 0, to <= l.items.count, Int(from) <= to else { return .null }
            return .list(RList(Array(l.items[Int(from)..<to])))
        }
        on("bk.action.array.Contains") { _, v in
            switch v.get(0) {
            case .string(let c): return .bool(javaIndexOf(c.u16, javaToString(v.get(1)).u16, from: 0) >= 0)
            case .list(let c): return .bool(c.items.contains { equal($0, v.get(1)) })
            case .map(let c): return .bool(c.values.contains { equal($0, v.get(1)) })
            default: return .bool(false)
            }
        }
        on("bk.action.array.Put") { _, v in try put(try v.at(0), v.get(1), v.get(2), quiet: true); return .null }
        on("bk.action.mins.PutByVal") { _, v in try put(try v.at(0), v.get(1), v.get(2), quiet: false); return .null }
        on("bk.action.array.Remove") { _, v in
            guard let list = try v.at(0).list else { throw RuntimeError.bloks("array.Remove on \(kind(v.v[0]))") }
            let i = try index(v.get(1))
            if i < list.items.count {
                guard list.mutable else { throw RuntimeError.java("UnsupportedOperationException") }
                list.items.remove(at: i)
            }
            return .null
        }
        on("bk.action.array.Update") { _, v in
            guard let indices = v.get(1).list else { throw RuntimeError.bloks("array.Update indices") }
            guard let values = v.get(2).list else { throw RuntimeError.bloks("array.Update values") }
            if indices.items.count != values.items.count { throw RuntimeError.bloks("Malformatted Lispy: array.Update") }
            // The app stops quietly at the first bad write; earlier writes stay.
            do {
                for (i, k) in indices.items.enumerated() {
                    guard i < values.items.count else { break }
                    try put(try v.at(0), k, values.items[i], quiet: false)
                }
            } catch {}
            return .null
        }
        on("bk.action.array.SortedArray") { me, v in
            let src = try v.at(0).asList()
            var out = src.items
            try javaSort(&out) { x, y in
                let r = try me.call(try v.at(1), [x, y]).doubleValue ?? 0
                return r > 0 ? 1 : (r < 0 ? -1 : 0)
            }
            return .list(RList(out))
        }
        func extreme(_ v: Bloks.Args, _ pick: (Double, Double) -> Double) -> RV {
            let nums = (v.get(0).list?.items ?? []).compactMap(\.doubleValue)
            guard var m = nums.first else { return .null }
            for x in nums.dropFirst() { m = pick(m, x) }
            return .double(m)
        }
        on("bk.action.array.Max") { _, v in extreme(v, javaMax) }
        on("bk.action.array.Min") { _, v in extreme(v, javaMin) }

        // ---- Maps ----
        on("bk.action.map.Make") { _, v in
            let keys = try v.at(0).asList(), values = try v.at(1).asList()
            if keys.items.count != values.items.count { throw RuntimeError.bloks("Malformatted Lispy: map.Make") }
            let m = RMap()
            for (i, k) in keys.items.enumerated() { m.set(k, values.items[i]) }
            return .map(m)
        }
        on("bk.action.map.Get") { _, v in
            switch v.get(0) {
            case .map(let c): return c.get(v.get(1)) ?? .null
            case .list(let c):
                let i = try int(v.get(1))
                return i >= 0 && Int(i) < c.items.count ? c.items[Int(i)] : .null
            default: throw RuntimeError.bloks("map.Get on \(kind(v.get(0)))")
            }
        }
        on("bk.action.map.Merge") { _, v in
            let m = RMap()
            for x in v.v { if let src = x.map { for (k, y) in src.entries { m.set(k, y) } } }
            return .map(m)
        }
        on("bk.action.map.Keys") { _, v in .list(RList(try v.at(0).asMap().keys)) }
        on("bk.action.map.Values") { _, v in .list(RList(try v.at(0).asMap().values)) }
        on("bk.action.map.Remove") { _, v in
            if v.count > 0, let m = v.v[0].map, m.mutable { m.remove(v.get(1)) }
            return .null
        }
        on("bk.action.map.Update") { _, v in
            let target = try v.at(0).asMap()
            let src = try v.at(1).asMap()
            guard target.mutable else { throw RuntimeError.java("UnsupportedOperationException") }
            for (k, x) in src.entries { target.set(k, x) }
            return .null
        }
        on("bk.action.map.Filter") { me, v in
            let src = try v.at(0).asMap()
            let m = RMap()
            for (k, x) in src.entries where try strict(try me.call(v.get(1), [k, x])) { m.set(k, x) }
            return .map(m)
        }

        // ---- mins ----
        on("bk.action.mins.CallRuntime") { _, v in try runtime(try int(try v.at(0)), Array(v.v.dropFirst())) }
        on("bk.action.mins.GetByValOr") { _, v in
            switch v.get(0) {
            case .map(let c): return c.get(v.get(1)) ?? (c.containsKey(v.get(1)) ? .null : v.get(2))
            case .list(let c):
                let i = try int(v.get(1))
                return i >= 0 && Int(i) < c.items.count ? c.items[Int(i)] : v.get(2)
            default: return v.get(2)
            }
        }
        on("bk.action.mins.InByVal") { _, v in
            switch v.get(1) {
            case .map(let c): return .bool(c.containsKey(v.get(0)))
            case .list(let c): let i = try int(v.get(0)); return .bool(i >= 0 && Int(i) < c.items.count)
            default: return .bool(false)
            }
        }
        on("bk.action.mins.TypeOf") { _, v in .int(typeOf(v.get(0))) }
        on("bk.action.mins.AssertType") { _, v in
            let want = try int(v.get(1))
            let t = typeOf(v.get(0))
            if t == want || (want == 100 && (t == 3 || t == 4)) { return v.get(0) }
            throw RuntimeError.bloks("type \(t) is not \(want)")
        }
        on("bk.action.mins.ToBool") { _, v in .bool(truthy(v.get(0))) }
        on("bk.action.mins.ToInt32", "bk.action.mins.Trunc", "bk.action.i32.Convert") { _, v in .int(try toI32(v.get(0))) }
        on("bk.action.i64.Convert") { _, v in .long(try toI64(v.get(0))) }
        on("bk.action.f32.Convert") { _, v in norm(try num(v.get(0))) }
        on("bk.action.mins.Raise") { _, v in throw RuntimeError.bloks("raised: \(javaToString(v.get(0)))") }
        on("bk.action.mins.BinAsr") { _, v in .int(try toI32(try v.at(0)) >> (try toI32(try v.at(1)) & 31)) }
        on("bk.action.mins.BinNot") { _, v in .int(~(try toI32(try v.at(0)))) }
        on("bk.action.mins.BinShl") { _, v in .int(try toI32(try v.at(0)) << (try toI32(try v.at(1)) & 31)) }
        on("bk.action.mins.BinShr") { _, v in
            let x = UInt32(bitPattern: try toI32(try v.at(0))) >> UInt32(try toI32(try v.at(1)) & 31)
            return norm(Double(x))
        }
        on("bk.action.mins.BinXor") { _, v in .int(try toI32(try v.at(0)) ^ (try toI32(try v.at(1)))) }
        on("bk.action.mins.IMul") { _, v in .int(try toI32(try v.at(0)) &* (try toI32(try v.at(1)))) }
        on("bk.action.mins.Int64And") { _, v in .long(try toI64(try v.at(0)) & (try toI64(try v.at(1)))) }
        on("bk.action.mins.Int64Or") { _, v in .long(try toI64(try v.at(0)) | (try toI64(try v.at(1)))) }
        on("bk.action.mins.Int64Xor") { _, v in .long(try toI64(try v.at(0)) ^ (try toI64(try v.at(1)))) }
        on("bk.action.mins.Int64Not") { _, v in .long(~(try toI64(try v.at(0)))) }
        on("bk.action.mins.Int64Shl") { _, v in .long(try toI64(try v.at(0)) << (try toI64(try v.at(1)) & 63)) }
        on("bk.action.mins.Int64Asr") { _, v in .long(try toI64(try v.at(0)) >> (try toI64(try v.at(1)) & 63)) }
        on("bk.action.mins.Int64Shr") { _, v in
            .long(Int64(bitPattern: UInt64(bitPattern: try toI64(try v.at(0))) >> UInt64(try toI64(try v.at(1)) & 63)))
        }
        on("bk.action.mins.Int64Mod") { _, v in
            let d = try toI64(try v.at(1))
            if d == 0 { throw RuntimeError.bloks("Division by Zero") }
            return .long(try toI64(try v.at(0)).remainderReportingOverflow(dividingBy: d).partialValue)
        }
        on("bk.action.mins.ContainerClone") { _, v in
            switch try v.at(0) {
            case .list(let c): return .list(RList(c.items))
            case .map(let c): return .map(c.copy())
            default: throw RuntimeError.bloks("ContainerClone of \(kind(v.v[0]))")
            }
        }
        on("bk.action.mins.ImmutableClone") { _, v in
            switch v.get(0) {
            case .list(let c): return .list(RList(c.items, cls: .unmodifiable))
            case .map(let c): return .map(c.copy(cls: .unmodifiable))
            default: return v.get(0)
            }
        }
        on("bk.action.mins.DelByVal") { _, v in
            guard let m = try v.at(0).map else { throw RuntimeError.bloks("DelByVal on \(kind(v.v[0]))") }
            guard m.mutable else { throw RuntimeError.java("UnsupportedOperationException") }
            m.remove(v.get(1))
            return .null
        }
        on("bk.action.mins.VectorAppend") { _, v in
            guard let l = try v.at(0).list else { throw RuntimeError.bloks("VectorAppend on \(kind(v.v[0]))") }
            guard l.mutable else { throw RuntimeError.java("UnsupportedOperationException") }
            l.items.append(v.get(1))
            return .null
        }
        on("bk.action.mins.Chr16", "bk.action.mins.EqArgCount", "bk.action.mins.GetArguments", "bk.action.mins.ToUint32",
           "bk.action.mins.VectorResize", "bk.action.splice.Apply", "bk.action.splice.Get", "bk.action.bloks.Timestamp",
           "bk.action.bloks.TimestampOfLastTouchUp") { _, _ in .null }

        // ---- Core helpers ----
        on("bk.action.core.AsNonnull") { _, v in
            if v.get(0).isNull { throw RuntimeError.bloks("AsNonnull on null") }
            return v.get(0)
        }
        on("null") { _, v in .bool(v.get(0).isNull) }
        on("bk.action.core.Let") { me, v in v.get(0).isNull ? .null : try me.call(v.get(1), [v.get(0)]) }
        on("bk.action.function.BindWithArrayV2") { _, v in
            guard let f = v.get(0).lambda else { throw RuntimeError.bloks("bind on \(kind(v.get(0)))") }
            guard let list = v.get(1).list, !list.items.isEmpty else { return v.get(0) }
            return .lambda(Bloks.Lambda(body: f.body, bound: list, ctx: f.ctx))
        }
        on("data.Get") { _, v in
            guard let n = v.get(0).node else { return .null }
            return n.runtimeAttr(Int(try int(try v.at(1))))
        }
        on("pando.As") { _, v in
            guard let m = v.get(0).map else { return .null }
            let x = m.get(try v.at(1)) ?? .null
            return x.isNull ? .null : .map(m)
        }
        on("pando.Read") { _, v in try pandoWalk(v, require: false) }
        on("pando.Require") { _, v in try pandoWalk(v, require: true) }
        on("bk.action.react.NormalizeChildren") { _, v in
            switch v.get(0) {
            case .null: return .list(RList.EMPTY)
            case .list(let c): return c.items.allSatisfy(isChild) ? v.get(0) : .list(RList(c.items.filter(isChild)))
            default: return isChild(v.get(0)) ? .list(RList([v.get(0)], cls: .singleton)) : .list(RList.EMPTY)
            }
        }

        // ---- Strings ----
        on("bk.action.string.Concat") { _, v in
            if case .string(let x) = v.get(0), case .string(let y) = v.get(1) { return .string(x + y) }
            return try arith(v.get(0), v.get(1), +, &+)
        }
        on("bk.action.string.ValueOfNumber") { _, v in .string(try valueOfNumber(v.get(0))) }
        on("bk.action.string.ValueOfNumberInBase") { _, v in
            guard let radix = try v.at(1).asNumber().intValue else { return .null }
            if radix < 2 || radix > 36 { throw RuntimeError.bloks("radix parameter of string.ValueOfNumberInBase must be between 2 and 36") }
            return .string(javaLongToString(try v.at(0).asNumber().longValue!, radix: Int(radix)))
        }
        on("bk.action.string.JsonEncode", "bk.action.string.JsonEncodeV2") { _, v in .string(Bloks.BloksJson.encode(v.get(0), boolsAsInts: true)) }
        on("bk.action.string.JsonEncodeV3") { _, v in .string(Bloks.BloksJson.encode(v.get(0), boolsAsInts: false)) }
        on("bk.action.string.JsonDecode", "bk.action.string.JsonDecodeArray") { _, v in
            guard let s = v.get(0).string else { return .null }
            return try Bloks.BloksJson.decode(s)
        }
        on("bk.action.string.Join") { _, v in
            let list = try v.at(1).asList()
            let sep = try v.at(0).asString()
            return .string(try list.items.map { try $0.asString() }.joined(separator: sep))
        }
        on("bk.action.string.Contains") { _, v in .bool(javaIndexOf(try v.at(0).asString().u16, try v.at(1).asString().u16, from: 0) >= 0) }
        on("bk.action.string.StartsWith") { _, v in
            let s = try v.at(0).asString().u16, p = try v.at(1).asString().u16
            return .bool(s.count >= p.count && Array(s[0..<p.count]) == p)
        }
        on("bk.action.string.ToLowerCase") { _, v in .string(javaLowerCase(try v.at(0).asString())) }
        on("bk.action.string.ToUpperCase") { _, v in .string(javaUpperCase(try v.at(0).asString())) }
        on("bk.action.string.Trim") { _, v in .string(kotlinTrim(try v.at(0).asString())) }
        on("bk.action.string.SplitWithString") { _, v in
            let s = try v.at(0).asString()
            // Kotlin stores `v[1] as String` straight into split's vararg String[]: a non-string is an ArrayStoreException.
            guard case .string(let d) = try v.at(1) else { throw RuntimeError.java(v.v[1].isNull ? "NullPointerException" : "ArrayStoreException") }
            return .list(RList(kotlinSplit(s, d).map(RV.string)))
        }
        on("bk.action.string.MatchesRegex") { _, v in
            let re = try javaRegex(try v.at(1).asString())
            return .bool(re.matchesWhole(try v.at(0).asString()))
        }
        on("bk.action.string.Replace") { _, v in
            let re = try javaRegex(try v.at(1).asString())
            let s = try v.at(0).asString(), r = try v.at(2).asString()
            return .string(try truthy(v.get(3)) ? re.replaceFirst(s, r) : re.replaceAll(s, r))
        }
        on("bk.action.string.ReplaceAll") { _, v in
            .string(kotlinReplace(try v.at(0).asString(), try v.at(1).asString(), try v.at(2).asString()))
        }
        on("bk.action.string.AsInteger") { _, v in
            guard let s = v.get(0).string else { return .null }
            return kotlinToInt(kotlinTrim(s)).map(RV.int) ?? .null
        }
        on("bk.action.string.AsLong") { _, v in
            guard let s = v.get(0).string else { return .null }
            return kotlinParseInteger(kotlinTrim(s)).map(RV.long) ?? .null
        }
        on("bk.action.string.Base64Encode") { _, v in .string(Data(javaUtf8Bytes(try v.at(0).asString())).base64EncodedString()) }
        on("bk.action.string.ParseUrl") { _, v in try parseUrl(try v.at(0).asString()) }
        on("bk.action.string.EncryptPassword") { me, v in
            let s = try v.at(0).asString()
            return .string(s.isEmpty ? s : "#PWD_ENC:0:\(me.env.nowMillis() / 1000):\(s)")
        }

        // ---- JavaScript-flavoured helpers ----
        on("bk.action.js.string.Replace") { _, v in
            let s = try v.at(0).asString(), pattern = try v.at(1).asString()
            if pattern.isEmpty { return .string(try v.at(2).asString() + s) }
            return .string(kotlinReplaceFirst(s, pattern, try v.at(2).asString()))
        }
        on("bk.action.js.string.ReplaceAll") { _, v in
            let s = try v.at(0).asString(), pattern = try v.at(1).asString(), replacement = try v.at(2).asString()
            if pattern.isEmpty {
                var out: [UInt16] = []
                for c in s.utf16 { out += replacement.utf16; out.append(c) }
                out += replacement.utf16
                return .string(String(u16: out))
            }
            return .string(kotlinReplace(s, pattern, replacement))
        }
        on("bk.action.js.string.CharAt") { _, v in
            let s = try v.at(0).asString().u16, i = try v.at(1).asNumber().intValue!
            return .string(i >= 0 && Int(i) < s.count ? String(u16: [s[Int(i)]]) : "")
        }
        on("bk.action.js.string.CharCodeAt") { _, v in
            let s = try v.at(0).asString().u16, i = try v.at(1).asNumber().intValue!
            return i >= 0 && Int(i) < s.count ? .int(Int32(s[Int(i)])) : .double(.nan)
        }
        on("bk.action.js.string.IndexOf") { _, v in
            let s = try v.at(0).asString().u16, t = try v.at(1).asString().u16
            let from = max(Int(v.get(2).intValue ?? 0), 0)
            return callInt(javaIndexOf(s, t, from: from))
        }
        on("bk.action.js.string.LastIndexOf") { _, v in
            let s = try v.at(0).asString().u16
            let pos = min(max(Int(v.get(2).intValue ?? Int32(truncatingIfNeeded: s.count)), 0), s.count)
            return callInt(javaLastIndexOf(s, try v.at(1).asString().u16, from: pos))
        }
        on("bk.action.js.string.Repeat") { _, v in
            let s = try v.at(0).asString(), n = try v.at(1).asNumber().intValue!
            if n < 0 { throw RuntimeError.bloks("RangeError: Invalid count value: \(n)") }
            // kotlin.text.repeat sizes StringBuilder(n * length) in Int arithmetic: a wrapped negative size throws first.
            let len = Int32(truncatingIfNeeded: s.utf16.count)
            if n > 1 && len > 1 && n &* len < 0 { throw RuntimeError.java("NegativeArraySizeException") }
            return .string(String(repeating: s, count: Int(n)))
        }
        on("bk.action.js.string.Slice") { _, v in
            let s = try v.at(0).asString().u16
            func clamp(_ x: Int32) -> Int { min(max(x < 0 ? Int(x) + s.count : Int(x), 0), s.count) }
            let start = clamp(try v.at(1).asNumber().intValue!)
            let end = clamp(v.get(2).intValue ?? Int32(truncatingIfNeeded: s.count))
            return .string(start < end ? String(u16: s[start..<end]) : "")
        }
        on("bk.action.js.string.Substring") { _, v in
            let s = try v.at(0).asString().u16
            let a = min(max(Int(try v.at(1).asNumber().intValue!), 0), s.count)
            let b = min(max(Int(v.get(2).intValue ?? Int32(truncatingIfNeeded: s.count)), 0), s.count)
            return .string(String(u16: s[min(a, b)..<max(a, b)]))
        }
        on("bk.action.js.string.Trim") { _, v in .string(kotlinTrim(try v.at(0).asString()) { kotlinIsWhitespace($0) || $0 == 0xFEFF }) }
        on("bk.action.js.number.IsInteger") { _, v in
            guard let d = v.get(0).doubleValue else { return .bool(false) }
            return .bool(d.isFinite && d == javaRint(d))
        }
        on("bk.action.js.array.IndexOf") { _, v in
            let list = try v.at(0).asList().items
            var from = Int(v.get(2).intValue ?? 0)
            if from < 0 { from = max(from + list.count, 0) }
            var i = from
            while i < list.count { if strictEqual(list[i], try v.at(1)) { return callInt(i) }; i += 1 }
            return .int(-1)
        }
        on("bk.action.js.array.LastIndexOf") { _, v in
            let list = try v.at(0).asList().items
            if list.isEmpty { return .int(-1) }
            var from = Int(v.get(2).intValue ?? Int32(list.count - 1))
            if from >= list.count { from = list.count - 1 }
            if from < 0 { from += list.count }
            if from < 0 { return .int(-1) }
            var i = from
            while i >= 0 { if strictEqual(list[i], try v.at(1)) { return callInt(i) }; i -= 1 }
            return .int(-1)
        }
        on("bk.action.js.array.Find") { me, v in
            let list = try v.at(0).asList()
            for (i, x) in list.items.enumerated() where try strict(try me.call(try v.at(1), [x, .long(Int64(i)), v.v[0]])) { return x }
            return .null
        }
        on("bk.action.js.array.FindIndex") { me, v in
            let list = try v.at(0).asList()
            for (i, x) in list.items.enumerated() where try strict(try me.call(try v.at(1), [x, .long(Int64(i)), v.v[0]])) { return .long(Int64(i)) }
            return .long(-1)
        }
        on("bk.action.js.array.At") { _, v in
            let l = try v.at(0).asList().items, i = Int(try v.at(1).asNumber().intValue!)
            let j = i < 0 ? i + l.count : i
            return j >= 0 && j < l.count ? l[j] : .null
        }
        on("bk.action.js.array.Slice") { _, v in
            let l = try v.at(0).asList().items
            func clamp(_ x: Int32) -> Int { min(max(x < 0 ? Int(x) + l.count : Int(x), 0), l.count) }
            let start = clamp(try v.at(1).asNumber().intValue!)
            let end = clamp(v.get(2).intValue ?? Int32(truncatingIfNeeded: l.count))
            return .list(RList(start < end ? Array(l[start..<end]) : []))
        }
        on("bk.action.js.array.Join") { _, v in
            guard case .list(let l) = try v.at(0) else { throw RuntimeError.java(v.v[0].isNull ? "NullPointerException" : "ClassCastException") }
            let sep = v.get(1).isNull ? "," : jsString(v.get(1))
            return .string(l.items.map { $0.isNull ? "" : jsString($0) }.joined(separator: sep))
        }
        on("bk.action.js.syntax.StrictEqual") { _, v in .bool(strictEqual(v.get(0), v.get(1))) }

        // ---- Numbers ----
        on("bk.action.f32.Eq", "bk.action.i32.Eq", "bk.action.i64.Eq") { _, v in .bool(equal(v.get(0), v.get(1))) }
        on("bk.action.f32.Gt", "bk.action.i32.Gt", "bk.action.i64.Gt") { _, v in .bool(try compare(v.get(0), v.get(1)) > 0) }
        on("bk.action.f32.Lt", "bk.action.i32.Lt", "bk.action.i64.Lt") { _, v in .bool(try compare(v.get(0), v.get(1)) < 0) }
        on("bk.action.mins.Ge") { _, v in .bool(try compare(v.get(0), v.get(1)) >= 0) }
        on("bk.action.mins.Le") { _, v in .bool(try compare(v.get(0), v.get(1)) <= 0) }
        on("bk.action.f32.Add", "bk.action.i32.Add", "bk.action.i64.Add", "bk.action.num.Add") { _, v in try arith(v.get(0), v.get(1), +, &+) }
        on("bk.action.f32.Sub", "bk.action.i32.Sub", "bk.action.i64.Sub", "bk.action.num.Sub") { _, v in try arith(v.get(0), v.get(1), -, &-) }
        on("bk.action.f32.Mul", "bk.action.i32.Mul", "bk.action.i64.Mul", "bk.action.num.Mul") { _, v in try arith(v.get(0), v.get(1), *, &*) }
        on("bk.action.f32.Div") { _, v in norm(try num(try v.at(0)) / num(try v.at(1))) }
        on("bk.action.i32.Div") { _, v in norm((try num(try v.at(0)) / num(try v.at(1))).rounded(.towardZero)) }
        on("bk.action.i32.Mod") { _, v in norm((try num(try v.at(0))).truncatingRemainder(dividingBy: try num(try v.at(1))).rounded(.towardZero)) }
        on("bk.action.i64.Div") { _, v in
            let d = try toI64(try v.at(1))
            if d == 0 { throw RuntimeError.bloks("Division by Zero") }
            return .long(try toI64(try v.at(0)).dividedReportingOverflow(by: d).partialValue)
        }
        on("bk.action.i32.And") { _, v in .int(try toI32(try v.at(0)) & (try toI32(try v.at(1)))) }
        on("bk.action.i32.Or") { _, v in .int(try toI32(try v.at(0)) | (try toI32(try v.at(1)))) }
        on("bk.action.i32.Rand") { me, v in
            let a = try num(try v.at(0)), b = try num(try v.at(1))
            return norm((a + (b - a) * me.env.random()).rounded(.towardZero))
        }
        on("bk.action.f32.Log") { _, v in norm(Foundation.log(try v.at(0).asNumber().doubleValue!)) }
        on("bk.action.f32.Pow") { _, v in norm(Foundation.pow(try v.at(0).asNumber().doubleValue!, try v.at(1).asNumber().doubleValue!)) }
        on("bk.action.f32.Sqrt") { _, v in norm((try v.at(0).asNumber().doubleValue!).squareRoot()) }
        on("bk.action.f32.Cos") { _, v in norm(Foundation.cos(javaToRadians(try v.at(0).asNumber().doubleValue!))) }
        on("bk.action.f32.Sin") { _, v in norm(Foundation.sin(javaToRadians(try v.at(0).asNumber().doubleValue!))) }
        on("bk.action.num.Pow") { _, v in try pow(try v.at(0), try v.at(1)) }
        on("bk.action.math.Max") { _, v in
            guard var m = try v.v.first.map(num) else { throw RuntimeError.java("NoSuchElementException") }
            for x in v.v.dropFirst() { m = javaMax(m, try num(x)) }
            return norm(m)
        }
        on("bk.action.math.Min") { _, v in
            guard var m = try v.v.first.map(num) else { throw RuntimeError.java("NoSuchElementException") }
            for x in v.v.dropFirst() { m = javaMin(m, try num(x)) }
            return norm(m)
        }
        on("bk.action.math.Abs") { _, v in norm(abs(try num(try v.at(0)))) }
        on("bk.action.math.Floor") { _, v in norm((try num(try v.at(0))).rounded(.down)) }
        on("bk.action.math.Ceil") { _, v in norm((try num(try v.at(0))).rounded(.up)) }
        on("bk.action.bool.Not") { _, v in .bool(!truthy(v.get(0))) }
        on("bk.action.bool.Or") { _, v in .bool(truthy(.int(try toI32(try v.at(0)) | (try toI32(try v.at(1)))))) }
        on("bk.action.bool.And") { _, v in .bool(truthy(.int(try toI32(try v.at(0)) & (try toI32(try v.at(1)))))) }

        // ---- Time and locale ----
        on("bk.action.io.CurrentTimeMillis", "bk.action.io.CurrentTimeMillisV2") { me, _ in .long(me.env.nowMillis()) }
        on("bk.action.bloks.TimestampOfLastTouchUpV2") { _, _ in .long(-1) }
        on("bk.action.GetClientTimezone") { me, _ in .string(me.env.timeZone) }
        on("bk.action.StringToTimestamp") { me, v in
            guard v.count > 1, let text = v.v[0].string, let pattern = v.v[1].string,
                  let t = javaParseTimestamp(text, pattern: pattern, timeZone: me.env.timeZone) else { return .null }
            return .long(t)
        }
        on("bk.action.GetDatetimeText") { me, v in try datetime(v, zone: me.env.timeZone) }
        on("bk.action.currency.GetFormattedCurrency") { _, v in
            let code = try v.at(0).asString()
            let digits = try v.at(1).asString()
            guard let s = javaCurrencyFormat(code: code, digits: digits) else { throw RuntimeError.java("IllegalArgumentException") }
            return .string(s)
        }
        on("bk.action.i18n.LanguagePackResolveFbt", "bk.action.i18n.LanguagePackResolveFbtV2") { _, _ in .null }
        return t
    }()

    static func parseUrl(_ url: String) throws -> RV {
        let uri = javaUriParse(url)
        let params = RMap()
        if let q = uri?.rawQuery {
            for pair in kotlinSplit(q, "&") {
                let u = pair.u16
                let eq = u.firstIndex(of: 0x3D)
                let rawKey = eq.map { String(u16: u[..<$0]) } ?? pair
                guard let k = javaUrlDecode(rawKey) else { throw RuntimeError.java("IllegalArgumentException") }
                if !k.isEmpty && !params.containsKey(.string(k)) {
                    let rawValue = eq.map { String(u16: u[($0 + 1)...]) } ?? ""
                    guard let value = javaUrlDecode(rawValue) else { throw RuntimeError.java("IllegalArgumentException") }
                    params.set(.string(k), .string(value))
                }
            }
        }
        func s(_ x: String?) -> RV { x.map(RV.string) ?? .null }
        let m = RMap()
        m.set(.string("scheme"), s(uri?.scheme))
        m.set(.string("host"), s(uri?.host))
        m.set(.string("port"), uri.map { $0.port >= 0 ? RV.int($0.port) : .null } ?? .null)
        m.set(.string("path"), s(uri?.path))
        m.set(.string("url_params"), .map(params))
        m.set(.string("fragment"), s(uri?.fragment))
        return .map(m)
    }

    static func datetime(_ v: Bloks.Args, zone: String) throws -> RV {
        let seconds = try v.at(0).asNumber().longValue!
        let kind = try v.at(1).asString()
        func style(_ s: RV) -> String? { if let x = s.string, ["short", "medium", "long", "full"].contains(x) { return x }; return nil }
        let date = style(try v.at(2))
        let time = style(v.get(3)) ?? date ?? "medium"
        var pattern: String? = nil
        switch kind {
        case "date": if date == nil { pattern = try v.v[2].asString() }
        case "time", "datetime": break
        default: throw RuntimeError.bloks("Unknown dateformat type: \(kind)")
        }
        let tz = v.get(5).string ?? zone
        return .string(javaDateFormat(seconds: seconds, kind: kind, dateStyle: kind == "time" ? nil : (date ?? (kind == "datetime" ? "medium" : nil)),
                                      timeStyle: kind == "date" ? nil : time, pattern: pattern, timeZone: tz))
    }
}

/// Math.max / Math.min on doubles: NaN wins, -0.0 < 0.0.
func javaMax(_ a: Double, _ b: Double) -> Double {
    if a.isNaN || b.isNaN { return .nan }
    if a == 0 && b == 0 { return a.sign == .minus ? b : a }
    return a >= b ? a : b
}
func javaMin(_ a: Double, _ b: Double) -> Double {
    if a.isNaN || b.isNaN { return .nan }
    if a == 0 && b == 0 { return a.sign == .minus ? a : b }
    return a <= b ? a : b
}

/// Math.toRadians (JDK 25: angdeg * DEGREES_TO_RADIANS).
func javaToRadians(_ d: Double) -> Double { d * 0.017453292519943295 }

/// String.getBytes(UTF_8): a lone surrogate becomes '?'.
func javaUtf8Bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

/// String.toLowerCase(Locale.ROOT) / toUpperCase(Locale.ROOT).
func javaLowerCase(_ s: String) -> String {
    let scalars = Array(s.unicodeScalars)
    var out = String.UnicodeScalarView()
    for (i, c) in scalars.enumerated() {
        if c.value == 0x3A3 {
            // Final_Sigma: after a cased letter and not before one (case-ignorable scalars skipped both ways).
            var j = i - 1
            while j >= 0, scalars[j].properties.isCaseIgnorable { j -= 1 }
            var k = i + 1
            while k < scalars.count, scalars[k].properties.isCaseIgnorable { k += 1 }
            let final = j >= 0 && scalars[j].properties.isCased && !(k < scalars.count && scalars[k].properties.isCased)
            out.append(Unicode.Scalar(final ? 0x3C2 : 0x3C3)!)
        } else {
            out.append(contentsOf: c.properties.lowercaseMapping.unicodeScalars)
        }
    }
    return String(out)
}
func javaUpperCase(_ s: String) -> String { s.uppercased() }

/// java.util.Arrays.sort(T[], Comparator) for the sizes scripts sort: TimSort's binary insertion sort below 32
/// elements (exact, comparator call order included); a stable merge above that.
func javaSort(_ a: inout [Bloks.RV], _ c: (Bloks.RV, Bloks.RV) throws -> Int) throws {
    let n = a.count
    if n < 2 { return }
    if n < 32 {
        // countRunAndMakeAscending
        var runHi = 1
        if try c(a[runHi], a[0]) < 0 {
            runHi += 1
            while runHi < n, try c(a[runHi], a[runHi - 1]) < 0 { runHi += 1 }
            a[0..<runHi].reverse()
        } else {
            runHi += 1
            while runHi < n, try c(a[runHi], a[runHi - 1]) >= 0 { runHi += 1 }
        }
        // binarySort(a, 0, n, runHi)
        var start = runHi
        while start < n {
            let pivot = a[start]
            var left = 0, right = start
            while left < right {
                let mid = (left + right) >> 1
                if try c(pivot, a[mid]) < 0 { right = mid } else { left = mid + 1 }
            }
            var i = start
            while i > left { a[i] = a[i - 1]; i -= 1 }
            a[left] = pivot
            start += 1
        }
        return
    }
    func merge(_ x: [Bloks.RV]) throws -> [Bloks.RV] {
        if x.count < 2 { return x }
        let l = try merge(Array(x[..<(x.count / 2)])), r = try merge(Array(x[(x.count / 2)...]))
        var out: [Bloks.RV] = []
        var i = 0, j = 0
        while i < l.count && j < r.count {
            if try c(r[j], l[i]) < 0 { out.append(r[j]); j += 1 } else { out.append(l[i]); i += 1 }
        }
        return out + l[i...] + r[j...]
    }
    a = try merge(a)
}

extension Bloks.Node {
    /// `data.Get`: an attribute as the interpreter sees it. Converted once per attribute, so a script that changes a
    /// payload list sees its change on the next read, as Kotlin's shared ArrayList does.
    func runtimeAttr(_ id: Int) -> Bloks.RV {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        if let v = runtimeCache[id] { return v }
        let v = attrs[id].map(Bloks.RV.init) ?? .null
        runtimeCache[id] = v
        return v
    }
}
