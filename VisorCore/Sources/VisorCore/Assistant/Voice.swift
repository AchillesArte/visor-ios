import Foundation

public enum SpeechVoiceSupport: Int, Comparable, Sendable {
    case unavailable, language, region, variant

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public protocol SpeechSynthesisEngine: Sendable {
    func start() async throws
    func support(for language: String) -> SpeechVoiceSupport
    func select(_ language: String) -> SpeechVoiceSupport
    func synthesizeWave(_ text: String) async throws -> [UInt8]
    func close()
}

public protocol SpeechOpusEncoder: Sendable {
    /// Return raw packets of 48 kHz mono speech, without codec setup or end markers.
    func encode(_ samples: [Int16], bitRate: Int) async throws -> [[UInt8]]
}

public protocol SpeechSpeaker: Sendable {
    /// Use the application's output route. Leave system device defaults alone.
    func play(_ pcm: SpeechPcm) throws
    func stop()
}

public struct SpeechVoiceTiming: Sendable {
    public let startupMs: Int64
    public let synthesisMs: Int64

    public init(startupMs: Int64 = 10_000, synthesisMs: Int64 = 15_000) {
        self.startupMs = startupMs
        self.synthesisMs = synthesisMs
    }
}

public final class Voice: Sendable {
    private let lock = AsyncLock()
    private let engine: any SpeechSynthesisEngine
    private let encoder: any SpeechOpusEncoder
    private let timing: SpeechVoiceTiming
    private let ready = VoiceReadiness()

    public init(engine: any SpeechSynthesisEngine, encoder: any SpeechOpusEncoder,
                timing: SpeechVoiceTiming = .init()) {
        self.engine = engine
        self.encoder = encoder
        self.timing = timing
    }

    public func checkLanguage(_ language: String) async throws {
        try await lock.withLock {
            try await prepare()
            let required: SpeechVoiceSupport = Locale(identifier: language).languageCode == "zh" ? .region : .language
            guard engine.support(for: language) >= required, engine.select(language) >= required else {
                throw SpeechAudioError.noVoice(language)
            }
        }
    }

    public func speak(_ text: String, language: String) async throws -> [OpusPacket] {
        try await lock.withLock {
            try await prepare()
            if engine.support(for: language) >= .language { _ = engine.select(language) }
            guard let wave = try await withTimeoutOrNil(timing.synthesisMs, { [engine] in
                try await engine.synthesizeWave(text)
            }) else { throw TimeoutReached() }
            guard wave.count > 44 else { throw SpeechAudioError.synthesisFailed }
            return try await encode(SpeechAudio.parseWave(wave))
        }
    }

    public func encode(_ pcm: SpeechPcm) async throws -> [OpusPacket] {
        let samples = try SpeechAudio.resample(pcm.samples, from: pcm.rate, to: 48_000)
        let packets = try await encoder.encode(samples, bitRate: 32_000)
        return packets.filter { !$0.isEmpty }.map(OpusPacket.init(data:))
    }

    public func close() async {
        await lock.withLock {
            if await ready.isReady { engine.close() }
            await ready.set(false)
        }
    }

    private func prepare() async throws {
        guard await !ready.isReady else { return }
        do {
            let started = try await withTimeoutOrNil(timing.startupMs) { [engine] in
                try await engine.start()
                return true
            }
            guard started == true else { throw SpeechAudioError.engineStartTimedOut }
            await ready.set(true)
        } catch {
            engine.close()
            throw error
        }
    }

    public static func playAloud(_ pcm: SpeechPcm, speaker: any SpeechSpeaker,
                                 delay: @Sendable (Int64) async throws -> Void = { milliseconds in
                                     try await Task.sleep(for: .milliseconds(milliseconds))
                                 }) async throws {
        guard !pcm.samples.isEmpty else { throw SpeechAudioError.emptySpeech }
        guard pcm.rate > 0 else { throw SpeechAudioError.invalidRate }
        defer { speaker.stop() }
        try speaker.play(pcm)
        try await delay(Int64(pcm.samples.count) * 1_000 / Int64(pcm.rate) + 300)
    }
}

private actor VoiceReadiness {
    private(set) var isReady = false
    func set(_ value: Bool) { isReady = value }
}
