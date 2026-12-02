#if os(Windows)
import CVisorSpeech
import Foundation

public struct WindowsSpeechError: Error, Equatable {
    public let code: Int32
}

public final class WindowsSpeechSynthesis: SpeechSynthesisEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var selectedLanguage = ""

    public init() {}

    public func start() async throws {
        guard visor_speech_has_voice() != 0 else { throw SpeechAudioError.synthesisFailed }
    }

    public func support(for language: String) -> SpeechVoiceSupport {
        let tag = Array(language.utf16) + [0]
        return SpeechVoiceSupport(rawValue: Int(visor_speech_voice_support(tag))) ?? .unavailable
    }

    public func select(_ language: String) -> SpeechVoiceSupport {
        let availability = support(for: language)
        if availability != .unavailable { lock.withLock { selectedLanguage = language } }
        return availability
    }

    public func synthesizeWave(_ text: String) async throws -> [UInt8] {
        let language = lock.withLock { selectedLanguage }
        let answer = Deferred<[UInt8]>()
        DispatchQueue.global(qos: .userInitiated).async {
            do { answer.complete(try Self.render(text, language: language)) }
            catch { answer.completeExceptionally(error) }
        }
        return try await answer.await()
    }

    public func close() { lock.withLock { selectedLanguage = "" } }

    private static func render(_ text: String, language: String) throws -> [UInt8] {
        let tag = Array(language.utf16) + [0]
        let sentence = Array(text.utf16) + [0]
        var samples: UnsafeMutablePointer<Int16>?
        var count = 0
        let status = visor_speech_synthesize(tag, sentence, &samples, &count)
        defer { visor_speech_free(samples) }
        guard status == 0, let samples else { throw WindowsSpeechError(code: status) }
        let pcm = SpeechAudio.littleEndianPCM(Array(UnsafeBufferPointer(start: samples, count: count)))
        return wave16k(pcm)
    }

    private static func wave16k(_ pcm: [UInt8]) -> [UInt8] {
        func u32(_ value: Int) -> [UInt8] {
            (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
        var bytes = Array("RIFF".utf8)
        bytes += u32(36 + pcm.count)
        bytes += "WAVEfmt ".utf8
        bytes += u32(16)
        bytes += [1, 0, 1, 0] // PCM, one channel
        bytes += u32(16_000)
        bytes += u32(32_000)
        bytes += [2, 0, 16, 0] // bytes per frame, bits per sample
        bytes += "data".utf8
        bytes += u32(pcm.count)
        bytes += pcm
        return bytes
    }
}

/// Uses the locally installed desktop recognition model with an application-owned PCM stream.
public struct WindowsSpeechRecognizer: GlassesSpeechRecognizer {
    public init() {}

    public var isAvailable: Bool { visor_speech_has_recognizer() != 0 }
    // SAPI is local-only and has no second engine to fall back to.
    public var supportsOnDevice: Bool { false }
    public func language(for requested: String) -> String {
        requested.replacingOccurrences(of: "_", with: "-")
    }
    public func prepare(language: String) {}
    public func listen(_ options: SpeechRecognitionOptions) throws -> any SpeechRecognitionInput {
        try WindowsSpeechInput(language: options.language, partialResults: options.partialResults)
    }
}

private final class WindowsSpeechInput: SpeechRecognitionInput, @unchecked Sendable {
    let events: AsyncStream<SpeechRecognitionEvent>
    private let output: AsyncStream<SpeechRecognitionEvent>.Continuation
    private let handle: OpaquePointer

    init(language: String, partialResults: Bool) throws {
        guard let handle = visor_speech_create_input() else { throw SpeechAudioError.synthesisFailed }
        self.handle = handle
        (events, output) = AsyncStream.makeStream()
        DispatchQueue.global(qos: .userInitiated).async { self.run(language, partialResults: partialResults) }
    }

    func write(_ pcm: [Int16]) -> Bool {
        pcm.withUnsafeBufferPointer { visor_speech_write(handle, $0.baseAddress, $0.count) != 0 }
    }

    func finish() { visor_speech_finish(handle) }

    func stop() {
        visor_speech_stop(handle)
        output.finish()
    }

    deinit { visor_speech_destroy(handle) }

    private func run(_ language: String, partialResults: Bool) {
        let tag = Array(language.utf16) + [0]
        let status = visor_speech_recognize(handle, tag, partialResults ? 1 : 0, Self.report,
                                            Unmanaged.passUnretained(self).toOpaque())
        switch status {
        case 0: break // Completion of the event stream ends the recognition session.
        case -1: output.yield(.error(.languageUnsupported))
        default: output.yield(.error(.unexpected(Int(status))))
        }
        output.finish()
    }

    private static let report: visor_speech_report = { context, event, utf16, confidence in
        guard let context else { return }
        let input = Unmanaged<WindowsSpeechInput>.fromOpaque(context).takeUnretainedValue()
        input.publish(event, text: utf16, confidence: confidence)
    }

    private func publish(_ event: Int32, text: UnsafePointer<UInt16>?, confidence: Float) {
        switch event {
        case visor_speech_begin.rawValue: output.yield(.speechBegan)
        case visor_speech_writable.rawValue: output.yield(.writable)
        case visor_speech_partial.rawValue: output.yield(.partial(text.map(Self.string)))
        case visor_speech_segment.rawValue:
            output.yield(.segment(text.map(Self.string), confidence: confidence))
        default: break
        }
    }

    private static func string(_ pointer: UnsafePointer<UInt16>) -> String {
        var count = 0
        while pointer[count] != 0 { count += 1 }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF16.self)
    }
}
#endif
