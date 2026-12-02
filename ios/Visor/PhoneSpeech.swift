import AVFoundation
import VisorCore

enum PhoneSpeech {
    /// AVSpeechSynthesizer writes PCM chunks. Stage those in a private temporary file
    /// so the rate converter receives the complete utterance, including its final syllable.
    @MainActor static func encode(_ text: String) async throws -> [OpusPacket] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let synth = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-GB")
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            var file: AVAudioFile?
            var finished = false
            synth.write(utterance) { raw in
                guard !finished, let buffer = raw as? AVAudioPCMBuffer else { return }
                do {
                    if buffer.frameLength == 0 {
                        file = nil
                        finished = true
                        completion.resume()
                    } else {
                        if file == nil {
                            file = try AVAudioFile(forWriting: url, settings: buffer.format.settings,
                                                   commonFormat: buffer.format.commonFormat, interleaved: buffer.format.isInterleaved)
                        }
                        try file?.write(from: buffer)
                    }
                } catch {
                    finished = true
                    completion.resume(throwing: error)
                }
            }
        }
        withExtendedLifetime(synth) {}
        return try await Task.detached { try packets(from: url) }.value
    }

    // Opus on these glasses uses one 320-sample packet at 16 kHz.
    // The codec's default packet duration can vary across OS releases.
    static func opusFormat() -> AVAudioFormat? {
        guard let basic = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 16000,
                                                  AVNumberOfChannelsKey: 1]) else { return nil }
        var description = basic.streamDescription.pointee
        description.mFramesPerPacket = 320
        return AVAudioFormat(streamDescription: &description)
    }

    private static func packets(from url: URL) throws -> [OpusPacket] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, file.length < 20_000_000,
              let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let mono = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let resample = AVAudioConverter(from: file.processingFormat, to: mono)
        else { throw PhoneError("Unsupported speech format.") }
        try file.read(into: raw)
        let frames = ceil(Double(raw.frameLength) * 16000 / raw.format.sampleRate) + 1024
        guard let pcm = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)) else {
            throw PhoneError("Could not allocate speech samples.")
        }
        var error: NSError?, supplied = false
        let result = resample.convert(to: pcm, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true
            status.pointee = .haveData
            return raw
        }
        guard result != .error, pcm.frameLength > 0,
              let opus = opusFormat(),
              let encoder = AVAudioConverter(from: mono, to: opus),
              let samples = pcm.floatChannelData?[0]
        else { throw PhoneError("The iPhone could not initialise its Opus encoder.") }
        encoder.bitRate = 24000
        var offset = 0
        let count = Int(pcm.frameLength)
        var packets: [OpusPacket] = []
        while true {
            let compressed = AVAudioCompressedBuffer(format: opus, packetCapacity: 1,
                                                     maximumPacketSize: max(4096, encoder.maximumOutputPacketSize))
            let status = encoder.convert(to: compressed, error: &error) { requested, input in
                guard offset < count else { input.pointee = .endOfStream; return nil }
                let n = min(Int(requested), count - offset)
                guard n > 0, let chunk = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(n)),
                      let destination = chunk.floatChannelData?[0] else { input.pointee = .noDataNow; return nil }
                destination.update(from: samples.advanced(by: offset), count: n)
                chunk.frameLength = AVAudioFrameCount(n)
                offset += n
                input.pointee = .haveData
                return chunk
            }
            guard status != .error else { throw PhoneError("Opus encoding failed.") }
            if compressed.packetCount == 1 {
                let data = Data(bytes: compressed.data, count: Int(compressed.byteLength))
                let packet = OpusPacket(data: Array(data))
                guard packet.durationUs == 20000 else { throw PhoneError("The encoder produced an unexpected frame duration.") }
                packets.append(packet)
            }
            if status == .endOfStream { break }
            if compressed.packetCount == 0 { throw PhoneError("The Opus encoder stalled.") }
        }
        guard !packets.isEmpty else { throw PhoneError("The synthesiser returned no speech.") }
        return packets
    }
}
