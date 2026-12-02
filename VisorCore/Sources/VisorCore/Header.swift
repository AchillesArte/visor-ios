import Foundation

/// The header flags callers act on.
public struct HeaderFlags: Equatable {
    public let setType: Bool
    public let hasError: Bool
    public let isClosed: Bool
    public init(setType: Bool = false, hasError: Bool = false, isClosed: Bool = false) {
        self.setType = setType; self.hasError = hasError; self.isClosed = isClosed
    }
}

/// A parsed DataX message header.
public struct MessageInfo: Equatable {
    public let flags: HeaderFlags
    public let length: Int
    public let channelId: Int
    public let serviceId: Int
    public let messageType: Int
    public let errorId: Int
    public let headerLen: Int
    public var wireTotal: Int { 4 + length }
}

/// DataX 4-byte fixed header plus extension-tag codec. Ported from core/protocol/Header.kt.
public enum Header {
    static let tagServiceId = 1
    static let tagMessageType = 2
    static let tagErrorId = 3
    static let tagMessageTypeClosed = 4

    public static func parse(_ buf: [UInt8]) throws -> MessageInfo {
        if buf.count < 4 { throw ProtocolError.format("Buffer too short for fixed header: \(buf.count) < 4") }
        let b0 = Int(buf[0]), b1 = Int(buf[1]), b2 = Int(buf[2]), b3 = Int(buf[3])
        let hasExtension = (b0 & 0x80) != 0
        let payloadLen = ((b0 & 0x3F) << 8) | b1
        let channelId = (b2 << 8) | b3
        var serviceId = 0, messageType = 0, errorId = 0
        var setType = false, hasError = false, isClosed = false
        var headerLen = 4
        if hasExtension {
            var offset = 4
            let available = min(buf.count, 4 + payloadLen)
            while offset + 4 <= available {
                let tagByte = Int(buf[offset])
                let continuation = (tagByte >> 7) & 1
                let tagId = tagByte & 0x7F
                let value16 = (Int(buf[offset + 2]) << 8) | Int(buf[offset + 3])
                switch tagId {
                case tagServiceId: serviceId = value16; setType = true; if value16 == 0 { isClosed = true }
                case tagMessageType: messageType = value16; setType = true
                case tagErrorId: errorId = value16; hasError = true
                case tagMessageTypeClosed: messageType = value16; isClosed = true
                default: break
                }
                headerLen += 4; offset += 4
                if continuation == 0 { break }
            }
        }
        return MessageInfo(flags: HeaderFlags(setType: setType, hasError: hasError, isClosed: isClosed),
                           length: payloadLen, channelId: channelId, serviceId: serviceId,
                           messageType: messageType, errorId: errorId, headerLen: headerLen)
    }

    public static func build(channelId: Int, dataLen: Int, serviceId: Int? = nil,
                             messageType: Int? = nil, errorId: Int? = nil) -> [UInt8] {
        var tags: [(Int, Int)] = []
        if let s = serviceId { tags.append((tagServiceId, s & 0xFFFF)) }
        if let m = messageType { tags.append((tagMessageType, m & 0xFFFF)) }
        if let e = errorId { tags.append((tagErrorId, e & 0xFFFF)) }
        let extLen = tags.count * 4
        let payloadLen = extLen + dataLen
        precondition(payloadLen <= dataxMaxMessage, "payload length \(payloadLen) exceeds \(dataxMaxMessage)")
        let hasExtension = tags.isEmpty ? 0 : 1
        var out = [UInt8](repeating: 0, count: 4 + extLen)
        out[0] = UInt8((hasExtension << 7) | ((payloadLen >> 8) & 0x3F))
        out[1] = UInt8(payloadLen & 0xFF)
        out[2] = UInt8((channelId >> 8) & 0xFF)
        out[3] = UInt8(channelId & 0xFF)
        for (i, t) in tags.enumerated() {
            let at = 4 + 4 * i
            let continuation = i < tags.count - 1 ? 1 : 0
            out[at] = UInt8((continuation << 7) | (t.0 & 0x7F))
            out[at + 2] = UInt8((t.1 >> 8) & 0xFF)
            out[at + 3] = UInt8(t.1 & 0xFF)
        }
        return out
    }
}
