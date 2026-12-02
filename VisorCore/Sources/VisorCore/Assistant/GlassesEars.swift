import Foundation

public enum SpeechRecognitionEvent: Sendable {
    case speechBegan, writable, ended
    case partial(String?)
    case segment(String?, confidence: Float?)
    case result(String?, confidence: Float?)
    case error(SpeechRecognitionFailure)
}

public enum SpeechRecognitionFailure: Equatable, Sendable {
    case languageUnsupported, languageUnavailable, noMatch, speechTimeout, disconnected
    case unexpected(Int)
}

public struct SpeechRecognitionOptions: Equatable, Sendable {
    public let language: String
    public let onDevice: Bool
    public let partialResults: Bool
    public let fresh: Bool
    public var sampleRate: Int { 16_000 }
}

public protocol SpeechRecognitionInput: AnyObject, Sendable {
    var events: AsyncStream<SpeechRecognitionEvent> { get }
    /// Return false until capacity is available. Emit .writable once space opens.
    func write(_ pcm: [Int16]) -> Bool
    func finish()
    func stop()
}

public protocol GlassesSpeechRecognizer: Sendable {
    var isAvailable: Bool { get }
    var supportsOnDevice: Bool { get }
    func language(for requested: String) -> String
    func prepare(language: String)
    func listen(_ options: SpeechRecognitionOptions) throws -> any SpeechRecognitionInput
}

public protocol GlassesOpusDecoder: Sendable {
    /// Return the decoder's 48 kHz mono PCM buffers; the portable path converts them to 16 kHz.
    func decode(_ bytes: [UInt8], presentationUs: Int64) throws -> [[Int16]]
    func close()
}

public enum GlassesEarsEvent: Equatable, Sendable {
    case partial(String)
    case confidence(Float)
    case utterance(String, startMs: Int64, endMs: Int64)
    case problem(String)
    case done
}

/// Tracks unavailable on-device models across sessions, as the Kotlin implementation does.
final class SpeechModelAvailability: @unchecked Sendable {
    static let shared = SpeechModelAvailability()
    private let lock = NSLock()
    private var unavailable: Set<String> = []

    func contains(_ language: String) -> Bool {
        lock.withLock { unavailable.contains(language) }
    }

    func record(_ language: String) {
        _ = lock.withLock { unavailable.insert(language) }
    }
}

public actor GlassesEars {
    public nonisolated let events: AsyncStream<GlassesEarsEvent>
    private let output: AsyncStream<GlassesEarsEvent>.Continuation
    private let recognizer: any GlassesSpeechRecognizer
    private let makeDecoder: @Sendable () throws -> any GlassesOpusDecoder
    private let now: @Sendable () -> Int64
    private let modelAvailability: SpeechModelAvailability
    private let requestedLanguage: String
    private let partialResults: Bool
    private var microphone = GlassesMicrophone()
    private var decoder: (any GlassesOpusDecoder)?
    private var input: (any SpeechRecognitionInput)?
    private var listener: Task<Void, Never>?
    private var waitingPCM: [[Int16]] = []
    private var generation = 0
    private var drained = false
    private var language = ""
    private var usingOnDevice = false
    private var reconnected = false
    private var accepting = false
    private var closed = false
    private var speechFrom: Int64 = 0
    private var restarts: [Int64] = []

    public init(language: String, partialResults: Bool = false,
                recognizer: any GlassesSpeechRecognizer,
                decoder: @escaping @Sendable () throws -> any GlassesOpusDecoder) {
        self.init(language: language, partialResults: partialResults, recognizer: recognizer,
                  decoder: decoder, now: { Int64(monotonicNanos() / 1_000_000) },
                  modelAvailability: .shared)
    }

    init(language: String, partialResults: Bool, recognizer: any GlassesSpeechRecognizer,
         decoder: @escaping @Sendable () throws -> any GlassesOpusDecoder,
         now: @escaping @Sendable () -> Int64, modelAvailability: SpeechModelAvailability) {
        self.requestedLanguage = language
        self.partialResults = partialResults
        self.recognizer = recognizer
        self.makeDecoder = decoder
        self.now = now
        self.modelAvailability = modelAvailability
        (events, output) = AsyncStream.makeStream()
    }

    public func start() {
        guard !accepting, !closed, decoder == nil else { return }
        guard recognizer.isAvailable else {
            output.yield(.problem("This computer has no speech recognition"))
            return
        }
        do {
            decoder = try makeDecoder()
        } catch {
            output.yield(.problem("No Opus decoder: \(error)"))
            return
        }
        accepting = true
        listen(fresh: true)
    }

    public func hear(_ chunk: [UInt8]) {
        guard accepting, let decoder else { return }
        var decoded: [[Int16]] = []
        microphone.receive(chunk) { packet, time in
            if let buffers = try? decoder.decode(packet, presentationUs: time * 1_000) {
                decoded += buffers.map(SpeechAudio.downsampleOpusPCM)
            }
        }
        for pcm in decoded { hearPCM(pcm) }
    }

    public func hearPCM(_ pcm: [Int16]) {
        guard accepting, waitingPCM.count < 800 else { return }
        waitingPCM.append(pcm)
        drain()
    }

    public func finish() {
        guard accepting else { return }
        accepting = false
        if let chunk = microphone.firstMalformedChunk {
            let hex = chunk.prefix.map { String(format: "%02x", Int($0)) }.joined()
            output.yield(.problem("a microphone chunk of \(chunk.count) bytes did not parse: " + hex))
        }
        drain()
    }

    public func stop() { close() }

    deinit {
        listener?.cancel()
        input?.stop()
        decoder?.close()
        output.finish()
    }

    private func listen(fresh: Bool) {
        listener?.cancel()
        input?.stop()
        input = nil
        generation += 1
        let session = generation
        language = recognizer.language(for: requestedLanguage)
        if fresh {
            usingOnDevice = recognizer.supportsOnDevice && !modelAvailability.contains(language)
        }
        do {
            let opened = try recognizer.listen(.init(language: language, onDevice: usingOnDevice,
                                                     partialResults: partialResults, fresh: fresh))
            input = opened
            drained = false
            listener = Task { [weak self] in
                for await event in opened.events {
                    if Task.isCancelled { return }
                    await self?.receive(event, session: session)
                }
                if !Task.isCancelled { await self?.receive(.ended, session: session) }
            }
            drain()
        } catch {
            output.yield(.problem("Speech recognition could not start: \(error)"))
            close()
        }
    }

    private func drain() {
        guard let input, !drained else { return }
        let written = waitingPCM.prefix(while: input.write).count
        waitingPCM.removeFirst(written)
        if !accepting, waitingPCM.isEmpty {
            drained = true
            input.finish()
        }
    }

    func receive(_ event: SpeechRecognitionEvent, session: Int) {
        guard session == generation, !closed else { return }
        switch event {
        case .speechBegan: speechFrom = microphone.clockMs
        case .writable: drain()
        case .partial(let value):
            if partialResults, let value = clean(value) { output.yield(.partial(value)) }
        case .segment(let value, let confidence): heard(value, confidence: confidence)
        case .result(let value, let confidence):
            heard(value, confidence: confidence)
            ended()
        case .ended: ended()
        case .error(let error): failed(error)
        }
    }

    private func heard(_ text: String?, confidence: Float?) {
        defer { speechFrom = 0 }
        guard let text = clean(text) else { return }
        if let confidence, confidence > 0 { output.yield(.confidence(confidence)) }
        let end = microphone.clockMs
        output.yield(.utterance(text, startMs: speechFrom > 0 ? speechFrom : end, endMs: end))
    }

    private func clean(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private func ended() {
        guard accepting else { close(); return }
        let time = now()
        restarts.append(time)
        if restarts.count > 5 { restarts.removeFirst() }
        guard restarts.count < 5 || time - restarts[0] >= 5_000 else {
            output.yield(.problem("speech recognition keeps ending at once; stopped listening"))
            close()
            return
        }
        listen(fresh: false)
    }

    private func failed(_ error: SpeechRecognitionFailure) {
        switch error {
        case .languageUnsupported, .languageUnavailable:
            if usingOnDevice {
                modelAvailability.record(language)
                output.yield(.problem("no on-device speech model for \(language); asking the phone to download it, using its usual recogniser meanwhile"))
                recognizer.prepare(language: requestedLanguage)
                listen(fresh: true)
            } else {
                terminal(error)
            }
        case .noMatch, .speechTimeout: ended()
        case .disconnected where !reconnected:
            reconnected = true
            listen(fresh: true)
        default: terminal(error)
        }
    }

    private func terminal(_ error: SpeechRecognitionFailure) {
        let message: String
        switch error {
        case .languageUnsupported: message = "the phone has no speech recognition for \(language); stopped listening"
        case .languageUnavailable: message = "speech recognition for \(language) is unavailable; download its speech model or check the network"
        case .disconnected: message = "speech recognition error 11 for \(language); stopped listening"
        case .unexpected(let code): message = "speech recognition error \(code) for \(language); stopped listening"
        default: message = "speech recognition stopped for \(language)"
        }
        output.yield(.problem(message))
        close()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        accepting = false
        waitingPCM.removeAll()
        listener?.cancel()
        listener = nil
        input?.stop()
        input = nil
        decoder?.close()
        decoder = nil
        output.yield(.done)
        output.finish()
    }
}
