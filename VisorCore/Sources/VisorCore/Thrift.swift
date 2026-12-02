/// Thrift compact protocol reader, patcher and writer. Ported from core/protocol/Thrift.kt.
///
/// Parity notes, checked against the compiled Kotlin by message_vectors.json:
/// - Field ids are 32-bit and wrap as Kotlin `Int` does.
/// - Every out-of-range read throws `ProtocolError.format`, as Kotlin's `guardingFormat` does.
/// - Maps and structs keep the first position of a repeated key and its last value (LinkedHashMap).

public enum ThriftType {
    public static let stop = 0, trueValue = 1, falseValue = 2, i8 = 3, i16 = 4, i32 = 5, i64 = 6
    public static let double = 7, binary = 8, list = 9, set = 10, map = 11, structure = 12
    /// fbthrift compact only: 4 bytes, big-endian.
    public static let float = 13
}

/// A map key as Kotlin's `mapKey` leaves it: String, Int or Long. Binary keys become hex strings and
/// booleans "true"/"false". `opaque` holds a key Kotlin turns into text with `toString()` (a double,
/// list, map or struct key); its text is not promised to match the JVM's.
public enum ThriftKey: Hashable {
    case string(String)
    case int(Int32)
    case long(Int64)
    case opaque(String)
}

/// An ordered map with LinkedHashMap's put semantics.
public struct ThriftOrderedMap<K: Hashable>: Equatable {
    public private(set) var keys: [K] = []
    public private(set) var storage: [K: ThriftValue] = [:]
    public init() {}
    public subscript(key: K) -> ThriftValue? { storage[key] }
    public var count: Int { keys.count }
    public var entries: [(key: K, value: ThriftValue)] { keys.map { ($0, storage[$0]!) } }
    mutating func put(_ key: K, _ value: ThriftValue) {
        if storage.updateValue(value, forKey: key) == nil { keys.append(key) }
    }
}

public indirect enum ThriftValue: Equatable {
    case bool(Bool)
    /// I8 reads unsigned, 0 to 255 (a Kotlin Int).
    case i8(Int)
    /// I16, I32 and I64 (a Kotlin Long).
    case int(Int64)
    /// DOUBLE, and FLOAT widened to Double.
    case double(Double)
    case string(String)
    /// BIN that is not strict UTF-8.
    case binary([UInt8])
    case list([ThriftValue])
    case map(ThriftOrderedMap<ThriftKey>)
    case structure(ThriftStruct)
}

public typealias ThriftStruct = ThriftOrderedMap<Int>

public enum Thrift {

    // MARK: read

    /// Zigzag decode of an unsigned varint.
    static func zz(_ n: UInt64) -> Int64 { Int64(bitPattern: (n >> 1) ^ (0 &- (n & 1))) }

    @inline(__always)
    static func byte(_ b: [UInt8], _ i: Int) throws -> UInt8 {
        guard i >= 0, i < b.count else { throw ProtocolError.format("truncated struct: index \(i) out of bounds for length \(b.count)") }
        return b[i]
    }

    private struct FieldHead { let fid: Int32; let type: Int; let offset: Int }

    /// The struct field header at `at`, or nil at STOP or the end of `b`.
    private static func fieldHead(_ b: [UInt8], _ at: Int, _ lastFid: Int32) throws -> FieldHead? {
        if at >= b.count { return nil }
        let h = Int(b[at])
        if h == ThriftType.stop { return nil }
        let delta = h >> 4
        let type = h & 0x0F
        if delta != 0 { return FieldHead(fid: lastFid &+ Int32(delta), type: type, offset: at + 1) }
        let v = try Wire.decodeVarint(b, at + 1)
        return FieldHead(fid: Int32(truncatingIfNeeded: zz(v.value)), type: type, offset: v.offset)
    }

    private static func collectionHeader(_ b: [UInt8], _ start: Int) throws -> (size: Int, etype: Int, offset: Int) {
        var i = start
        let h = Int(try byte(b, i))
        var size = h >> 4
        let etype = h & 0x0F
        i += 1
        if size == 15 {
            let v = try Wire.decodeVarint(b, i)
            guard v.value <= UInt64(Int32.max) else {
                throw ProtocolError.format("collection size \(Int64(bitPattern: v.value)) out of range at \(v.offset)")
            }
            size = Int(v.value)
            i = v.offset
        }
        return (size, etype, i)
    }

    private static func mapHeader(_ b: [UInt8], _ start: Int) throws -> (size: Int, ktype: Int, vtype: Int, offset: Int) {
        let v = try Wire.decodeVarint(b, start)
        guard v.value <= UInt64(Int32.max) else {
            throw ProtocolError.format("map size \(Int64(bitPattern: v.value)) out of range at \(v.offset)")
        }
        let size = Int(v.value)
        if size == 0 { return (0, 0, 0, v.offset) }
        let kv = Int(try byte(b, v.offset))
        return (size, kv >> 4, kv & 0x0F, v.offset + 1)
    }

    /// A BIN length clamped to what is there, as the Kotlin reader does.
    private static func binSpan(_ b: [UInt8], _ start: Int) throws -> (lengthStart: Int, dataStart: Int, end: Int, next: Int) {
        let len = try Wire.decodeVarint(b, start)
        let i = len.offset
        let remaining = UInt64(b.count - i)
        let fits = Int64(bitPattern: len.value) >= 0 && len.value <= remaining
        let take = fits ? Int(len.value) : Int(remaining)
        return (start, i, i + take, fits ? i + take : b.count)
    }

    private static func bigEndian(_ b: [UInt8], _ i: Int, _ size: Int) throws -> UInt64 {
        guard i >= 0, i + size <= b.count else { throw ProtocolError.format("truncated struct: need \(size) bytes at \(i)") }
        var v: UInt64 = 0
        for k in 0..<size { v = (v << 8) | UInt64(b[i + k]) }
        return v
    }

    private static func littleEndian(_ b: [UInt8], _ i: Int, _ size: Int) throws -> UInt64 {
        guard i >= 0, i + size <= b.count else { throw ProtocolError.format("truncated struct: need \(size) bytes at \(i)") }
        var v: UInt64 = 0
        for k in stride(from: size - 1, through: 0, by: -1) { v = (v << 8) | UInt64(b[i + k]) }
        return v
    }

    /// One Thrift value of type `t`, and the index just past it.
    private static func readValue(_ b: [UInt8], _ start: Int, _ t: Int) throws -> (ThriftValue, Int) {
        var i = start
        switch t {
        case ThriftType.trueValue: return (.bool(true), i)
        case ThriftType.falseValue: return (.bool(false), i)
        case ThriftType.i8: return (.i8(Int(try byte(b, i))), i + 1)
        case ThriftType.i16, ThriftType.i32, ThriftType.i64:
            let v = try Wire.decodeVarint(b, i)
            return (.int(zz(v.value)), v.offset)
        case ThriftType.double:
            return (.double(Double(bitPattern: try littleEndian(b, i, 8))), i + 8)
        case ThriftType.float:
            return (.double(Double(Float(bitPattern: UInt32(try bigEndian(b, i, 4))))), i + 4)
        case ThriftType.binary:
            let s = try binSpan(b, i)
            let bytes = Array(b[s.dataStart..<s.end])
            if let text = strictUtf8(bytes) { return (.string(text), s.next) }
            return (.binary(bytes), s.next)
        case ThriftType.list, ThriftType.set:
            let h = try collectionHeader(b, i)
            i = h.offset
            var out: [ThriftValue] = []   // no capacity hint: the count is peer controlled
            for _ in 0..<h.size {
                let (v, next) = try readElement(b, i, h.etype)
                i = next
                out.append(v)
            }
            return (.list(out), i)
        case ThriftType.map:
            let h = try mapHeader(b, i)
            i = h.offset
            var out = ThriftOrderedMap<ThriftKey>()
            for _ in 0..<h.size {
                let (k, ki) = try readElement(b, i, h.ktype)
                let (v, vi) = try readElement(b, ki, h.vtype)
                i = vi
                out.put(mapKey(k), v)
            }
            return (.map(out), i)
        case ThriftType.structure:
            let (fields, next) = try readStruct(b, i)
            return (.structure(fields), next)
        default:
            throw ProtocolError.format("unknown thrift type \(t) at offset \(start)")
        }
    }

    /// A bool inside a list, set or map is a byte of its own: 1 is true, anything else false.
    private static func readElement(_ b: [UInt8], _ start: Int, _ t: Int) throws -> (ThriftValue, Int) {
        if t == ThriftType.trueValue || t == ThriftType.falseValue {
            return (.bool(Int(try byte(b, start)) == ThriftType.trueValue), start + 1)
        }
        return try readValue(b, start, t)
    }

    static func mapKey(_ value: ThriftValue) -> ThriftKey {
        switch value {
        case .string(let s): return .string(s)
        case .i8(let v): return .int(Int32(v))
        case .int(let v): return .long(v)
        case .binary(let bytes): return .string(hex(bytes))
        case .bool(let v): return .string(v ? "true" : "false")
        default: return .opaque(String(describing: value))
        }
    }

    static func hex(_ bytes: [UInt8]) -> String {
        let digits: [Character] = Array("0123456789abcdef")
        var s = ""
        s.reserveCapacity(bytes.count * 2)
        for b in bytes { s.append(digits[Int(b >> 4)]); s.append(digits[Int(b & 0x0F)]) }
        return s
    }

    /// Strict UTF-8 (no replacement), or nil so the caller keeps the bytes.
    static func strictUtf8(_ bytes: [UInt8]) -> String? {
        var it = bytes.makeIterator()
        var decoder = UTF8()
        var out = String.UnicodeScalarView()
        while true {
            switch decoder.decode(&it) {
            case .scalarValue(let s): out.append(s)
            case .emptyInput: return String(out)
            case .error: return nil
            }
        }
    }

    private static func readStruct(_ b: [UInt8], _ offset: Int) throws -> (ThriftStruct, Int) {
        var out = ThriftStruct()
        var fid: Int32 = 0
        var i = offset
        while true {
            guard let head = try fieldHead(b, i, fid) else { return (out, i < b.count ? i + 1 : i) }
            fid = head.fid
            let (v, next) = try readValue(b, head.offset, head.type)
            i = next
            out.put(Int(fid), v)
        }
    }

    public static func loads(_ b: [UInt8]) throws -> ThriftStruct { try readStruct(b, 0).0 }

    /// The bytes of top-level struct field `fid` as written, to pass a sub-struct on unread.
    public static func rawStruct(_ b: [UInt8], _ fid: Int) throws -> [UInt8]? {
        var at = 0
        var cur: Int32 = 0
        while true {
            guard let head = try fieldHead(b, at, cur) else { return nil }
            cur = head.fid
            let end = try readValue(b, head.offset, head.type).1
            if Int(cur) == fid { return head.type == ThriftType.structure ? Array(b[head.offset..<end]) : nil }
            at = end
        }
    }

    // MARK: write helpers

    static func zigzagVarint32(_ value: Int32) -> [UInt8] {
        let v = Int64(value)
        return Wire.encodeVarintUnsigned((v << 1) ^ (v >> 31))
    }

    static func zigzagVarint64(_ value: Int64) -> [UInt8] {
        Wire.encodeVarintUnsigned((value << 1) ^ (value >> 63))
    }

    /// Used only for the long-form field header; Kotlin shifts the 32-bit id by 15.
    static func zigzagVarint16(_ value: Int32) -> [UInt8] {
        let v = Int64(value)
        return Wire.encodeVarintUnsigned((v << 1) ^ (v >> 15))
    }

    // MARK: patching

    private struct Span { let lengthStart: Int; let dataEnd: Int; let value: [UInt8] }

    private static func scanStrings(_ b: [UInt8], _ start: Int, _ out: inout [Span]) throws -> Int {
        var i = start
        var fid: Int32 = 0
        while true {
            guard let head = try fieldHead(b, i, fid) else { return i < b.count ? i + 1 : i }
            fid = head.fid
            i = try scanValue(b, head.offset, head.type, &out)
        }
    }

    private static func scanElement(_ b: [UInt8], _ start: Int, _ t: Int, _ out: inout [Span]) throws -> Int {
        (t == ThriftType.trueValue || t == ThriftType.falseValue) ? start + 1 : try scanValue(b, start, t, &out)
    }

    private static func scanValue(_ b: [UInt8], _ start: Int, _ t: Int, _ out: inout [Span]) throws -> Int {
        var i = start
        switch t {
        case ThriftType.trueValue, ThriftType.falseValue: return i
        case ThriftType.i8: return i + 1
        case ThriftType.i16, ThriftType.i32, ThriftType.i64: return try Wire.decodeVarint(b, i).offset
        case ThriftType.double: return i + 8
        case ThriftType.float: return i + 4
        case ThriftType.binary:
            let s = try binSpan(b, i)
            // The scan always moves to the clamped end, never backwards.
            out.append(Span(lengthStart: s.lengthStart, dataEnd: s.end, value: Array(b[s.dataStart..<s.end])))
            return s.end
        case ThriftType.list, ThriftType.set:
            let h = try collectionHeader(b, i)
            i = h.offset
            for _ in 0..<h.size { i = try scanElement(b, i, h.etype, &out) }
            return i
        case ThriftType.map:
            let h = try mapHeader(b, i)
            i = h.offset
            for _ in 0..<h.size {
                i = try scanElement(b, i, h.ktype, &out)
                i = try scanElement(b, i, h.vtype, &out)
            }
            return i
        case ThriftType.structure: return try scanStrings(b, i, &out)
        default: throw ProtocolError.format("bad element type \(t) at \(start)")
        }
    }

    /// `raw` with every BIN field whose value (read leniently as UTF-8) is a key of `mapping`
    /// replaced, and the length varints fixed up.
    public static func replaceStrings(_ raw: [UInt8], _ mapping: [String: [UInt8]]) throws -> [UInt8] {
        var spans: [Span] = []
        _ = try scanStrings(raw, 0, &spans)
        var out = raw
        for span in spans.sorted(by: { $0.lengthStart > $1.lengthStart }) {
            guard let replacement = mapping[String(decoding: span.value, as: UTF8.self)] else { continue }
            let tailStart = min(span.dataEnd, out.count)
            out = Array(out[0..<span.lengthStart]) + Wire.encodeVarintUnsigned(UInt64(replacement.count))
                + replacement + Array(out[tailStart..<out.count])
        }
        return out
    }

    /// Flip a top-level boolean field in place.
    public static func setBool(_ raw: [UInt8], _ fid: Int, _ value: Bool) throws -> [UInt8] {
        var at = 0
        var cur: Int32 = 0
        while true {
            guard let head = try fieldHead(raw, at, cur) else { return raw }
            cur = head.fid
            if Int(cur) == fid && (head.type == ThriftType.trueValue || head.type == ThriftType.falseValue) {
                let want = value ? ThriftType.trueValue : ThriftType.falseValue
                if head.type == want { return raw }
                var out = raw
                out[at] = (raw[at] & 0xF0) | UInt8(want)
                return out
            }
            at = try readValue(raw, head.offset, head.type).1
        }
    }
}

/// A minimal compact-protocol struct writer.
public final class ThriftWriter {
    private var buf: [UInt8] = []
    private var last: Int32 = 0

    public init() {}

    private func header(_ fid: Int, _ t: Int) {
        let id = Int32(truncatingIfNeeded: fid)
        let delta = id &- last
        if (1...15).contains(delta) {
            buf.append(UInt8((Int(delta) << 4) | t))
        } else {
            buf.append(UInt8(t))
            buf += Thrift.zigzagVarint16(id)
        }
        last = id
    }

    @discardableResult public func bool(_ fid: Int, _ v: Bool) -> ThriftWriter {
        header(fid, v ? ThriftType.trueValue : ThriftType.falseValue); return self
    }

    @discardableResult public func i32(_ fid: Int, _ v: Int32) -> ThriftWriter {
        header(fid, ThriftType.i32); buf += Thrift.zigzagVarint32(v); return self
    }

    @discardableResult public func i64(_ fid: Int, _ v: Int64) -> ThriftWriter {
        header(fid, ThriftType.i64); buf += Thrift.zigzagVarint64(v); return self
    }

    @discardableResult public func str(_ fid: Int, _ v: String) -> ThriftWriter { str(fid, Array(v.utf8)) }

    @discardableResult public func str(_ fid: Int, _ v: [UInt8]) -> ThriftWriter {
        header(fid, ThriftType.binary)
        buf += Wire.encodeVarintUnsigned(UInt64(v.count)) + v
        return self
    }

    /// Append a nested struct whose body was produced by another writer.
    @discardableResult public func structure(_ fid: Int, _ body: [UInt8]) -> ThriftWriter {
        header(fid, ThriftType.structure); buf += body; return self
    }

    @discardableResult public func listOfBinaries(_ fid: Int, _ items: [[UInt8]]) -> ThriftWriter {
        header(fid, ThriftType.list)
        let n = items.count
        if n < 15 {
            buf.append(UInt8(truncatingIfNeeded: (n << 4) | ThriftType.binary))
        } else {
            buf.append(UInt8(0xF0 | ThriftType.binary))
            buf += Wire.encodeVarintUnsigned(UInt64(n))
        }
        for item in items { buf += Wire.encodeVarintUnsigned(UInt64(item.count)) + item }
        return self
    }

    public func done() -> [UInt8] { buf + [0] }
}
