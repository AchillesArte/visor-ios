/// Minimal protobuf-lite primitives. Ported from core/protocol/Wire.kt.
///
/// Kotlin `Long` values are carried as `Int64` (same bit pattern), and varints as `UInt64`.
public enum Wire {

    // MARK: encode

    /// Kotlin `encodeVarint`: refuses a negative value.
    public static func encodeVarint(_ value: Int64) throws -> [UInt8] {
        guard value >= 0 else { throw ProtocolError.invalidArgument("varint must be non-negative, got \(value)") }
        return encodeVarintUnsigned(UInt64(value))
    }

    /// A varint whose value is read as unsigned.
    public static func encodeVarintUnsigned(_ value: UInt64) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(10)
        var remaining = value
        while true {
            let b = UInt8(remaining & 0x7F)
            remaining >>= 7
            out.append(remaining != 0 ? b | 0x80 : b)
            if remaining == 0 { return out }
        }
    }

    public static func encodeVarintUnsigned(_ value: Int64) -> [UInt8] {
        encodeVarintUnsigned(UInt64(bitPattern: value))
    }

    private static func tag(_ fieldNumber: Int, _ wireType: Int) throws -> [UInt8] {
        // Kotlin: (fieldNumber.toLong() shl 3) or wireType, then the non-negative check.
        try encodeVarint((Int64(Int32(truncatingIfNeeded: fieldNumber)) << 3) | Int64(wireType))
    }

    public static func fieldVarint(_ fieldNumber: Int, _ value: Int64) throws -> [UInt8] {
        try tag(fieldNumber, 0) + encodeVarint(value)
    }

    public static func fieldVarintUnsigned(_ fieldNumber: Int, _ value: Int64) throws -> [UInt8] {
        try tag(fieldNumber, 0) + encodeVarintUnsigned(value)
    }

    /// As `fieldVarintUnsigned`, but nothing for 0, as the firmware writes it.
    public static func fieldVarintNonZero(_ fieldNumber: Int, _ value: Int64) throws -> [UInt8] {
        value == 0 ? [] : try fieldVarintUnsigned(fieldNumber, value)
    }

    public static func fieldBytes(_ fieldNumber: Int, _ value: [UInt8]) throws -> [UInt8] {
        try tag(fieldNumber, 2) + encodeVarint(Int64(value.count)) + value
    }

    public static func fieldString(_ fieldNumber: Int, _ value: String) throws -> [UInt8] {
        try fieldBytes(fieldNumber, Array(value.utf8))
    }

    /// fixed32, little-endian.
    public static func fieldFloat(_ fieldNumber: Int, _ value: Float) throws -> [UInt8] {
        let bits = value.bitPattern
        return try tag(fieldNumber, 5) + (0..<4).map { UInt8(truncatingIfNeeded: bits >> (8 * $0)) }
    }

    /// fixed64, little-endian.
    public static func fieldDouble(_ fieldNumber: Int, _ value: Double) throws -> [UInt8] {
        let bits = value.bitPattern
        return try tag(fieldNumber, 1) + (0..<8).map { UInt8(truncatingIfNeeded: bits >> (8 * $0)) }
    }

    // MARK: decode

    /// A varint and the offset just past it; at most 64 bits.
    public static func decodeVarint(_ data: [UInt8], _ offset: Int) throws -> (value: UInt64, offset: Int) {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var at = offset
        while true {
            guard at >= 0, at < data.count else { throw ProtocolError.format("truncated varint") }
            let b = data[at]
            at += 1
            result |= UInt64(b & 0x7F) << shift   // bits past 63 drop, as Kotlin's shl does
            if b & 0x80 == 0 { return (result, at) }
            shift += 7
            if shift >= 64 { throw ProtocolError.format("varint too long") }
        }
    }

    public enum Value: Equatable {
        case varint(UInt64)
        case bytes([UInt8])
        case fixed32(UInt32)
        case fixed64(UInt64)
    }

    /// A parsed protobuf message: field number to the values read for it, in wire order.
    public struct Fields {
        private(set) var byField: [Int: [Value]] = [:]

        mutating func add(_ fieldNumber: Int, _ value: Value) { byField[fieldNumber, default: []].append(value) }

        public func bytes(_ fn: Int, default d: [UInt8] = []) -> [UInt8] {
            for case let .bytes(v) in byField[fn] ?? [] { return v }
            return d
        }

        /// Kotlin returns the varint as a signed Long; same bit pattern.
        public func varint(_ fn: Int, default d: Int64 = 0) -> Int64 {
            for case let .varint(v) in byField[fn] ?? [] { return Int64(bitPattern: v) }
            return d
        }

        public func float(_ fn: Int, default d: Float = 0) -> Float {
            for case let .fixed32(v) in byField[fn] ?? [] { return Float(bitPattern: v) }
            return d
        }

        public func double(_ fn: Int, default d: Double = 0) -> Double {
            for case let .fixed64(v) in byField[fn] ?? [] { return Double(bitPattern: v) }
            return d
        }

        public func repeatedBytes(_ fn: Int) -> [[UInt8]] {
            (byField[fn] ?? []).compactMap { if case let .bytes(v) = $0 { return v } else { return nil } }
        }

        public func repeatedVarints(_ fn: Int) -> [Int64] {
            (byField[fn] ?? []).compactMap { if case let .varint(v) = $0 { return Int64(bitPattern: v) } else { return nil } }
        }

        public func has(_ fn: Int) -> Bool { byField[fn] != nil }

        public func fieldNumbers() -> [Int] { byField.keys.sorted() }
    }

    private static func littleEndian(_ data: [UInt8], _ at: Int, _ size: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in stride(from: size - 1, through: 0, by: -1) { v = (v << 8) | UInt64(data[at + i]) }
        return v
    }

    /// Parse a flat protobuf message: varint, fixed and length-delimited fields.
    public static func parse(_ data: [UInt8]) throws -> Fields {
        var fields = Fields()
        var offset = 0
        let n = data.count
        while offset < n {
            let key = try decodeVarint(data, offset)
            offset = key.offset
            let fieldNumber = key.value >> 3
            guard fieldNumber <= UInt64(Int32.max) else {
                throw ProtocolError.format("field number \(fieldNumber) out of range")
            }
            let fn = Int(fieldNumber)
            switch key.value & 0x07 {
            case 0:
                let value = try decodeVarint(data, offset)
                offset = value.offset
                fields.add(fn, .varint(value.value))
            case 2:
                let length = try decodeVarint(data, offset)
                offset = length.offset
                // A length past the end takes what is there and ends the parse.
                let remaining = UInt64(n - offset)
                let signed = Int64(bitPattern: length.value)
                let fits = signed >= 0 && length.value <= remaining
                let take = fits ? Int(length.value) : Int(remaining)
                fields.add(fn, .bytes(Array(data[offset..<(offset + take)])))
                offset = fits ? offset + take : n
            case 5:
                if offset + 4 <= n { fields.add(fn, .fixed32(UInt32(littleEndian(data, offset, 4)))) }
                offset += 4
            case 1:
                if offset + 8 <= n { fields.add(fn, .fixed64(littleEndian(data, offset, 8))) }
                offset += 8
            default:
                throw ProtocolError.format("unsupported wire type \(key.value & 0x07) for field \(fn)")
            }
        }
        return fields
    }
}
