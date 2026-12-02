import Foundation

public struct SpeechPcm: Equatable, Sendable {
    public let samples: [Int16]
    public let rate: Int

    public init(samples: [Int16], rate: Int) {
        self.samples = samples
        self.rate = rate
    }
}

public struct OpusPacket: Equatable, Sendable {
    public let data: [UInt8]
    public let durationUs: Int64

    public init(data: [UInt8]) {
        self.data = data
        durationUs = opusDurationUs(data)
    }
}

func opusDurationUs(_ packet: [UInt8]) -> Int64 {
    guard let toc = packet.first else { return 0 }
    let config = Int(toc >> 3)
    let frame: Int64
    switch config {
    case 0..<12: frame = [10_000, 20_000, 40_000, 60_000][config & 3]
    case 12..<16: frame = [10_000, 20_000][config & 1]
    default: frame = [2_500, 5_000, 10_000, 20_000][config & 3]
    }
    switch toc & 3 {
    case 0: return frame
    case 1, 2: return frame * 2
    default: return frame * Int64(packet.count > 1 ? packet[1] & 63 : 1)
    }
}

public enum SpeechAudioError: Error, Equatable {
    case notWave, missingSamples, unsupportedWave(bits: Int, rate: Int)
    case invalidRate, emptySpeech, synthesisFailed, engineStartTimedOut, noVoice(String)
}

enum SpeechAudio {
    static func resample(_ input: [Int16], from: Int, to: Int) throws -> [Int16] {
        guard from > 0, to > 0 else { throw SpeechAudioError.invalidRate }
        guard from != to else { return input }
        let (scaled, overflow) = input.count.multipliedReportingOverflow(by: to)
        guard !overflow else { throw SpeechAudioError.invalidRate }
        return (0..<(scaled / from)).map { i in
            let position = Double(i) * Double(from) / Double(to)
            let index = Int(position)
            let a = Double(input[min(index, input.count - 1)])
            let b = Double(input[min(index + 1, input.count - 1)])
            return Int16(Int(a + (b - a) * (position - Double(index))))
        }
    }

    static func parseWave(_ bytes: [UInt8]) throws -> SpeechPcm {
        guard bytes.count > 12, bytes[0..<4].elementsEqual("RIFF".utf8),
              bytes[8..<12].elementsEqual("WAVE".utf8) else { throw SpeechAudioError.notWave }
        var offset = 12
        var format = WaveFormat()
        while offset <= bytes.count - 8 {
            let body = offset + 8
            let size = Int(Int32(bitPattern: u32(bytes, offset + 4, littleEndian: true)))
            switch String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self) {
            case "fmt " where bytes.count - body >= 16: format = WaveFormat(bytes, body)
            case "data": return try format.read(bytes, from: body, size: size)
            default: break
            }
            guard size >= 0 else { break }
            offset = body + size + (size & 1)
        }
        throw SpeechAudioError.missingSamples
    }

    struct WaveFormat {
        var rate = 0
        var channels = 1
        var bits = 16

        init() {}

        init(_ bytes: [UInt8], _ body: Int) {
            channels = max(1, Int(i16(bytes, body + 2)))
            rate = Int(Int32(bitPattern: u32(bytes, body + 4, littleEndian: true)))
            bits = Int(i16(bytes, body + 14))
        }

        func read(_ bytes: [UInt8], from body: Int, size: Int) throws -> SpeechPcm {
            guard rate > 0, bits == 16 else { throw SpeechAudioError.unsupportedWave(bits: bits, rate: rate) }
            let available = bytes.count - body
            let length = size > 0 ? min(size, available) : available
            let samples = (0..<(length / (2 * channels))).map { frame in
                var sum = 0
                for channel in 0..<channels {
                    sum += Int(i16(bytes, body + (frame * channels + channel) * 2))
                }
                return Int16(sum / channels)
            }
            return SpeechPcm(samples: samples, rate: rate)
        }
    }

    static func downsampleOpusPCM(_ input: [Int16]) -> [Int16] {
        (0..<(input.count / 3)).map {
            let start = $0 * 3
            return Int16((Int(input[start]) + Int(input[start + 1]) + Int(input[start + 2])) / 3)
        }
    }

    static func littleEndianPCM(_ samples: [Int16]) -> [UInt8] {
        samples.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }

    static func i16(_ bytes: [UInt8], _ at: Int) -> Int16 {
        Int16(bitPattern: UInt16(bytes[at]) | (UInt16(bytes[at + 1]) << 8))
    }

    static func u32(_ bytes: [UInt8], _ at: Int, littleEndian: Bool) -> UInt32 {
        let a = UInt32(bytes[at])
        let b = UInt32(bytes[at + 1])
        let c = UInt32(bytes[at + 2])
        let d = UInt32(bytes[at + 3])
        return littleEndian ? a | (b << 8) | (c << 16) | (d << 24)
                            : (a << 24) | (b << 16) | (c << 8) | d
    }
}
