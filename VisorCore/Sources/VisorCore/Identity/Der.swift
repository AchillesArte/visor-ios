import Foundation

/// Der.kt: just enough DER to walk the two structures core/identity meets (an EC private key, a trust record).
public struct DerReader {
    public static let INTEGER: UInt8 = 0x02
    public static let OCTET_STRING: UInt8 = 0x04
    public static let SEQUENCE: UInt8 = 0x30

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case truncated
        case notExpectedFormat
        /// A four-byte length whose end passes 2^31. The Kotlin overflows an Int there (an OutOfMemoryError or a
        /// zero-padded ~2 GB copy); this port refuses it.
        case tooLong

        public var description: String {
            switch self {
            case .truncated: return "the encoding is truncated"
            case .notExpectedFormat: return "the encoding is not in the expected format"
            case .tooLong: return "the encoding is too long"
            }
        }
    }

    private let data: [UInt8]
    private var position = 0

    public init(_ data: [UInt8]) { self.data = data }

    /// The contents of the next element, which must carry `expectedTag`.
    public mutating func read(_ expectedTag: UInt8) throws -> [UInt8] {
        guard position < data.count else { throw Failure.truncated }
        let tag = data[position]
        position += 1
        guard tag == expectedTag else { throw Failure.notExpectedFormat }
        var length = Int32(try nextByte())
        if length & 0x80 != 0 {
            let count = length & 0x7F
            // More than four length bytes is a value no structure here has; count 0 (indefinite) is not DER at all.
            guard count != 0, count <= 4 else { throw Failure.notExpectedFormat }
            length = 0
            for _ in 0..<count { length = (length << 8) | Int32(try nextByte()) }   // wraps as a Kotlin Int
        }
        guard length >= 0 else { throw Failure.truncated }
        let end = Int64(position) + Int64(length)
        guard end <= Int64(Int32.max) else { throw Failure.tooLong }
        guard end <= Int64(data.count) else { throw Failure.truncated }
        defer { position = Int(end) }
        return Array(data[position..<Int(end)])
    }

    /// The next element as a non-negative integer (`BigInteger(1, bytes)`): its big-endian magnitude, leading zeros
    /// removed (empty for zero).
    public mutating func readInteger() throws -> [UInt8] {
        Array(try read(Self.INTEGER).drop { $0 == 0 })
    }

    private mutating func nextByte() throws -> UInt8 {
        guard position < data.count else { throw Failure.truncated }
        defer { position += 1 }
        return data[position]
    }
}
