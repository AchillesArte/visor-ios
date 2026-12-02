/// Framing of the glasses' s0 microphone substream, independent of the Opus decoder.
public struct GlassesMicrophone {
    public init() {}
    private(set) var clockMs: Int64 = 0
    public private(set) var firstMalformedChunk: (count: Int, prefix: [UInt8])?
    private let groupedHeader = 9

    public mutating func receive(_ bytes: [UInt8], packet: ([UInt8], Int64) -> Void) {
        guard bytes.count >= 5 else { return }
        let length = Int(SpeechAudio.u32(bytes, 0, littleEndian: false))
        let valid = (1...(bytes.count - 4)).contains(length)
            ? untimed(bytes, packet: packet)
            : timed(bytes, packet: packet)
        if !valid, firstMalformedChunk == nil {
            firstMalformedChunk = (bytes.count, Array(bytes.prefix(64)))
        }
    }

    private mutating func untimed(_ bytes: [UInt8], packet: ([UInt8], Int64) -> Void) -> Bool {
        var at = 0
        while bytes.count - at >= 5 {
            let count = Int(SpeechAudio.u32(bytes, at, littleEndian: false))
            at += 4
            guard count > 0, count <= bytes.count - at else { return false }
            let record = Array(bytes[at..<(at + count)])
            packet(record, clockMs)
            clockMs += opusDurationUs(record) / 1_000
            at += count
        }
        return true
    }

    private mutating func timed(_ bytes: [UInt8], packet: ([UInt8], Int64) -> Void) -> Bool {
        var at = 0
        while bytes.count - at >= 16 {
            let length = Int(SpeechAudio.u32(bytes, at, littleEndian: true))
            let ms = Int64(SpeechAudio.u32(bytes, at + 4, littleEndian: true))
            let count = Int(SpeechAudio.u32(bytes, at + 8, littleEndian: false))
            if count > 0, count <= bytes.count - at - 16 {
                at += 16
                clockMs = ms
                packet(Array(bytes[at..<(at + count)]), ms)
                at += count
                continue
            }
            guard let packets = grouped(bytes, at: at + 4, length: length) else { return false }
            var time = ms
            for record in packets {
                clockMs = time
                packet(record, time)
                time += opusDurationUs(record) / 1_000
            }
            at += 4 + length
        }
        return true
    }

    private func grouped(_ bytes: [UInt8], at: Int, length: Int) -> [[UInt8]]? {
        guard length >= groupedHeader + 5, length <= bytes.count - at else { return nil }
        let end = at + length
        var cursor = at + groupedHeader
        var packets: [[UInt8]] = []
        while end - cursor >= 4 {
            let count = Int(SpeechAudio.u32(bytes, cursor, littleEndian: true))
            cursor += 4
            guard count > 0, count <= end - cursor else { return nil }
            packets.append(Array(bytes[cursor..<(cursor + count)]))
            cursor += count
        }
        return cursor == end ? packets : nil
    }
}
