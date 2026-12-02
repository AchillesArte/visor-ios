#if canImport(AVFoundation) && os(iOS)
import Foundation
import AVFoundation

/// iOS text to speech for the assistant's Voice, in place of WindowsSpeechSynthesis (SAPI): AVSpeechSynthesizer renders
/// to buffers, which become one 16-bit mono RIFF WAVE, the form SpeechAudio.parseWave reads. Untested on a device yet.
public final class AppleSpeechSynthesis: SpeechSynthesisEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var voice: AVSpeechSynthesisVoice?
    private var synthesizer: AVSpeechSynthesizer?

    public init() {}

    public func start() async throws {
        guard !AVSpeechSynthesisVoice.speechVoices().isEmpty else { throw SpeechAudioError.synthesisFailed }
    }

    public func support(for language: String) -> SpeechVoiceSupport {
        let wanted = language.replacingOccurrences(of: "_", with: "-").lowercased()
        let codes = AVSpeechSynthesisVoice.speechVoices().map { $0.language.lowercased() }
        if codes.contains(wanted) { return wanted.contains("-") ? .region : .language }
        let base = wanted.split(separator: "-").first.map(String.init) ?? wanted
        return codes.contains { $0.hasPrefix(base + "-") || $0 == base } ? .language : .unavailable
    }

    public func select(_ language: String) -> SpeechVoiceSupport {
        let s = support(for: language)
        if s != .unavailable {
            let v = AVSpeechSynthesisVoice(language: language.replacingOccurrences(of: "_", with: "-"))
                ?? AVSpeechSynthesisVoice(language: String(language.prefix(2)))
            lock.withLock { voice = v }
        }
        return s
    }

    public func synthesizeWave(_ text: String) async throws -> [UInt8] {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = lock.withLock { voice }
        let synth = AVSpeechSynthesizer()
        lock.withLock { synthesizer = synth }
        var samples: [Int16] = []
        var rate = 22_050.0
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<[UInt8], Error>) in
            var done = false
            synth.write(utterance) { buffer in
                guard !done else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                    done = true
                    if samples.isEmpty { c.resume(throwing: SpeechAudioError.synthesisFailed) }
                    else { c.resume(returning: Self.wave(samples, rate: Int(rate))) }
                    return
                }
                rate = pcm.format.sampleRate
                let n = Int(pcm.frameLength)
                if let f = pcm.floatChannelData?[0] {
                    for i in 0..<n { samples.append(Int16(max(-1, min(1, f[i])) * 32767)) }
                } else if let s = pcm.int16ChannelData?[0] {
                    samples.append(contentsOf: UnsafeBufferPointer(start: s, count: n))
                }
            }
        }
    }

    public func close() {
        lock.withLock { synthesizer?.stopSpeaking(at: .immediate); synthesizer = nil; voice = nil }
    }

    static func wave(_ samples: [Int16], rate: Int) -> [UInt8] {
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> ($0 * 8)) & 0xFF) } }
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        let data = samples.flatMap { le16(Int(UInt16(bitPattern: $0))) }
        return Array("RIFF".utf8) + le32(36 + data.count) + Array("WAVE".utf8)
            + Array("fmt ".utf8) + le32(16) + le16(1) + le16(1) + le32(rate) + le32(rate * 2) + le16(2) + le16(16)
            + Array("data".utf8) + le32(data.count) + data
    }
}
#endif
