import Foundation

/// AirShield substream framing: the one-byte outer header on each CoC frame.
/// Ported from core/protocol/Framing.kt (byte-for-byte).
public enum Framing {
    public static let streamMask = 0x3F
    public static let typeMask = 0xC0

    public static func pack(frameTypeValue: Int, streamId: Int, body: [UInt8]) -> [UInt8] {
        precondition((0...streamMask).contains(streamId), "stream id \(streamId) out of range")
        return [UInt8((frameTypeValue & typeMask) | (streamId & streamMask))] + body
    }

    public struct Frame: Equatable {
        public let type: Int
        public let streamId: Int
        public let body: [UInt8]
    }

    public static func unpack(_ data: [UInt8]) throws -> Frame {
        guard let first = data.first else { throw ProtocolError.format("empty frame") }
        let header = Int(first)
        return Frame(type: header & typeMask, streamId: header & streamMask, body: Array(data.dropFirst()))
    }
}

/// `format`: bytes off the link are malformed (Kotlin ProtocolFormatException).
/// `invalidArgument`: a caller broke a precondition (Kotlin IllegalArgumentException from `require`).
public enum ProtocolError: Error, Equatable { case format(String); case invalidArgument(String) }
