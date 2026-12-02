import Foundation

public enum BroadcastVideoCodec { case hevc, h264 }

/// Encodes the complete RTMP messages sent by one negotiated publication stream.
/// The caller writes each returned buffer serially to its transport.
public struct RTMPMediaEncoder {
    public let stream: Int32
    public let chunkSize: Int

    public init?(stream: Int32, chunkSize: Int = 4096) {
        guard chunkSize > 0 else { return nil }
        self.stream = stream
        self.chunkSize = chunkSize
    }

    private func bytes<T: FixedWidthInteger>(_ value: T, width: Int) -> [UInt8] {
        (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    func packet(channel: UInt8, type: UInt8, ms: Int64, body: [UInt8]) -> Data {
        let extended = ms >= 0xffffff
        let time = extended ? bytes(ms, width: 4) : []
        var result = Data([channel])
        result.append(contentsOf: bytes(extended ? 0xffffff : ms, width: 3))
        result.append(contentsOf: bytes(body.count, width: 3))
        result.append(type)
        result.append(contentsOf: bytes(stream, width: 4).reversed())
        result.append(contentsOf: time)
        var offset = 0
        while offset < body.count {
            if offset > 0 {
                result.append(0xc0 | channel)
                result.append(contentsOf: time)
            }
            let end = offset + min(chunkSize, body.count - offset)
            result.append(contentsOf: body[offset..<end])
            offset = end
        }
        return result
    }

    public func videoHeader(_ codec: BroadcastVideoCodec, record: [UInt8]) -> Data {
        let prefix: [UInt8] = codec == .hevc ? [0x90] + Array("hvc1".utf8) : [0x17,0,0,0,0]
        return packet(channel: 6, type: 9, ms: 0, body: prefix + record)
    }

    public func video(_ codec: BroadcastVideoCodec, ms: Int64, key: Bool, units: [UInt8]) -> Data {
        let prefix: [UInt8] = codec == .hevc
            ? [key ? 0x93 : 0xa3] + Array("hvc1".utf8)
            : [key ? 0x17 : 0x27,1,0,0,0]
        return packet(channel: 6, type: 9, ms: ms, body: prefix + units)
    }

    public func audioHeader(config: [UInt8]) -> Data {
        packet(channel: 4, type: 8, ms: 0, body: [0xaf,0] + config)
    }

    public func audio(ms: Int64, frame: [UInt8]) -> Data {
        packet(channel: 4, type: 8, ms: ms, body: [0xaf,1] + frame)
    }

    public func metadata(width: Int, height: Int, rate: Int, codec: BroadcastVideoCodec,
                         audio: (sampleRate: Int, channels: Int)?) -> Data {
        func key(_ s: String) -> [UInt8] { bytes(s.utf8.count, width: 2) + s.utf8 }
        func string(_ s: String) -> [UInt8] { [2] + key(s) }
        func number(_ n: Int) -> [UInt8] { [0] + bytes(Double(n).bitPattern, width: 8) }
        var fields = [(String, [UInt8])]()
        fields.append(("width", number(width)))
        fields.append(("height", number(height)))
        fields.append(("framerate", number(rate)))
        fields.append(("videocodecid", number(codec == .hevc ? 0x68766331 : 7)))
        fields.append(("encoder", string("Visor")))
        if let audio {
            fields.append(("audiocodecid", number(10)))
            fields.append(("audiosamplerate", number(audio.sampleRate)))
            fields.append(("stereo", [1, audio.channels > 1 ? 1 : 0]))
        }
        var body = string("@setDataFrame") + string("onMetaData")
        body.append(8)
        body += bytes(fields.count, width: 4)
        for (name, value) in fields { body += key(name) + value }
        body += [0,0,9]
        return packet(channel: 4, type: 18, ms: 0, body: body)
    }
}
