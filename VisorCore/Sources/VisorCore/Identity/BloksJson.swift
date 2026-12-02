import Foundation

extension Bloks {
    /// bloks/BloksJson.kt: JSON as Bloks writes it (`android.util.JsonWriter`): insertion order, and booleans as 1/0
    /// unless asked otherwise; and the decoder that reads kotlinx's JSON tree into runtime values.
    public enum BloksJson {
        public static func encode(_ x: RV, boolsAsInts: Bool) -> String {
            switch x {
            case .null: return ""
            case .map, .list:
                var out = ""
                write(&out, x, boolsAsInts)
                return out
            default: return Interpreter.javaToString(x)
            }
        }

        private static func write(_ out: inout String, _ x: RV, _ boolsAsInts: Bool) {
            switch x {
            case .null: out += "null"
            case .bool(let b): out += boolsAsInts ? (b ? "1" : "0") : (b ? "true" : "false")
            case .int(let i): out += String(i)
            case .long(let l): out += String(l)
            case .double(let d): out += d.isNaN || d.isInfinite ? "null" : javaDoubleToString(d)
            case .map(let m):
                out += "{"
                for (i, (k, v)) in m.entries.enumerated() {
                    if i > 0 { out += "," }
                    string(&out, Interpreter.javaToString(k))
                    out += ":"
                    write(&out, v, boolsAsInts)
                }
                out += "}"
            case .list(let l):
                out += "["
                for (i, v) in l.items.enumerated() {
                    if i > 0 { out += "," }
                    write(&out, v, boolsAsInts)
                }
                out += "]"
            default: string(&out, Interpreter.javaToString(x))
            }
        }

        private static func string(_ out: inout String, _ s: String) {
            var u: [UInt16] = [0x22]
            for c in s.utf16 {
                switch c {
                case 0x22: u += [0x5C, 0x22]
                case 0x5C: u += [0x5C, 0x5C]
                case 0x0A: u += [0x5C, 0x6E]
                case 0x0D: u += [0x5C, 0x72]
                case 0x09: u += [0x5C, 0x74]
                case 0x08: u += [0x5C, 0x62]
                case 0x0C: u += [0x5C, 0x66]
                default:
                    if c < 0x20 || c == 0x2028 || c == 0x2029 {
                        u += Array(String(format: "\\u%04x", Int(c)).utf16)
                    } else {
                        u.append(c)
                    }
                }
            }
            u.append(0x22)
            out += String(u16: u)
        }

        /// kotlinx `parseToJsonElement`, then numbers as Int when they fit, else Long, else Double.
        public static func decode(_ s: String) throws -> RV {
            guard let e = try? KJson.parse(s) else { throw RuntimeError.java("JsonDecodingException") }
            return from(e)
        }

        static func from(_ e: KJson) -> RV {
            switch e {
            case .null: return .null
            case .string(let s): return .string(s)
            case .literal(let c):
                if let b = kotlinxBoolean(c) { return .bool(b) }
                if let l = kotlinxLong(c) { return Int32(exactly: l).map(RV.int) ?? .long(l) }
                return kotlinToDouble(c).map(RV.double) ?? .null
            case .array(let a): return .list(RList(a.map(from)))
            case .object(let o):
                let m = RMap()
                for (k, v) in o.entries { m.set(.string(k), from(v)) }
                return .map(m)
            }
        }
    }
}
