import Foundation

/// The console supplies its answer provider here. The photo is optional for a voice-only turn.
public typealias AssistantAnswerer = @Sendable (_ question: String, _ photo: Data?) async throws -> String

/// Delivers a single phone-synthesised Oxide reply. The caller owns the channels and turn lifetime.
public struct AssistantReply: Sendable {
    public enum Channel: Sendable, Equatable { case message, stream }
    public typealias Send = @Sendable (Channel, Int?, [UInt8]) async throws -> Void

    private let send: Send
    private let pause: @Sendable (Int64) async throws -> Void

    public init(send: @escaping Send, pause: @escaping @Sendable (Int64) async throws -> Void = {
        try await Task.sleep(for: .microseconds($0))
    }) {
        self.send = send
        self.pause = pause
    }

    public func speak(id: String, streamID: String, transcript: String, text: String,
                      packets: [OpusPacket], simplified: Bool) async throws {
        guard !streamID.isEmpty, !packets.isEmpty else { throw SpeechAudioError.emptySpeech }
        let answer = try Oxide.varm(id, transcript: transcript, text: text)
        try await preamble(id, transcript)
        let mono = Int64(monotonicNanos() / 1_000_000)
        try await event(Oxide.EV_TTS_START_INFO, ThriftWriter().i64(1, wallTime).i64(2, mono).str(3, id).done())
        try await pause(20_000)
        let header = try Wire.fieldString(1, streamID) + Wire.fieldString(2, id)
            + Wire.fieldVarint(4, 1) + Wire.fieldVarint(7, 1) + Wire.fieldVarint(19, 1)
        try await transmit(.stream, Oxide.MT_STREAM_HEADER, header)
        try await audio(packets, firstAnswer: simplified ? answer : nil)
        try await transmit(.stream, Oxide.MT_STREAM_END, [])
        if !simplified { try await event(Oxide.EV_VOICE_ACTION_RESPONSE, answer) }
        try await event(Oxide.EV_MWA_VOICE_INTERACTION_COMPLETE,
                        Oxide.interactionComplete(id, text: text, streamed: true))
        let end = ThriftWriter().i64(1, wallTime).i64(2, mono).i64(3, 7000).str(4, id).done()
        try await event(Oxide.EV_TTS_END_INFO, end)
        try await answerAlive(mono)
    }

    /// A manual reply has no microphone stream. Use the glasses' built-in voice.
    public func say(id: String, text: String) async throws {
        let answer = try Oxide.varm(id, transcript: "", text: text, onGlasses: true)
        for (eventID, body) in Oxide.serverHello(id) {
            try await event(eventID, body)
            try await pause(20_000)
        }
        try await preamble(id, text)
        try await event(Oxide.EV_VOICE_ACTION_RESPONSE, answer)
        try await pause(20_000)
        try await event(Oxide.EV_MWA_VOICE_INTERACTION_COMPLETE, Oxide.interactionComplete(id, text: text))
        try await answerAlive(Int64(monotonicNanos() / 1_000_000))
    }

    public func end(id: String) async throws {
        try await event(Oxide.EV_MWA_VOICE_INTERACTION_COMPLETE, Oxide.interactionComplete(id, text: ""))
    }

    public func awaitingResponse(_ sequence: Int32) async throws {
        try await event(Oxide.EV_KEEP_AIR_SESSION_ALIVE,
                        ThriftWriter().str(1, "AwaitingResponse").i32(2, 20_000).i32(3, sequence).done())
    }

    private var wallTime: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func preamble(_ id: String, _ words: String) async throws {
        let transcription = ThriftWriter().str(1, words).i32(2, 0).str(4, "").bool(7, false).str(8, id).done()
        let understanding = ThriftWriter().str(1, id).bool(2, false).str(3, Oxide.REPLY_INTENT).bool(4, false).done()
        try await event(Oxide.EV_START_OF_USER_SPEECH, ThriftWriter().str(1, id).done())
        try await pause(20_000)
        try await event(Oxide.EV_FINAL_TRANSCRIPTION, transcription, type: 0)
        try await pause(20_000)
        try await event(Oxide.EV_ON_PHONE_UNDERSTANDING, understanding, type: 0)
        try await pause(20_000)
    }

    private func audio(_ packets: [OpusPacket], firstAnswer: [UInt8]?) async throws {
        let start = monotonicNanos()
        var due: Int64 = 0
        for index in stride(from: 0, to: packets.count, by: 2) {
            let group = packets[index..<min(index + 2, packets.count)]
            var frame: [UInt8] = []
            for packet in group {
                frame += withUnsafeBytes(of: UInt32(packet.data.count).littleEndian, Array.init)
                frame += packet.data
                due += packet.durationUs
            }
            // The bare header retains the stream's first message type in DataX.
            try await transmit(.stream, index == 0 ? Oxide.MT_STREAM_AUDIO : nil, frame)
            if index == 0, let firstAnswer { try await event(Oxide.EV_VOICE_ACTION_RESPONSE, firstAnswer) }
            let remaining = due - Int64((monotonicNanos() - start) / 1_000)
            if remaining > 0 { try await pause(remaining) }
        }
    }

    private func answerAlive(_ mono: Int64) async throws {
        let body = ThriftWriter().str(1, "VoiceActionResponseMessage").i32(2, Int32(mono & 0xFFFF)).i32(3, 1).done()
        try await event(Oxide.EV_KEEP_AIR_SESSION_ALIVE, body)
    }

    private func event(_ event: Int, _ body: [UInt8], type: Int = Oxide.MT_NET_EVENT) async throws {
        let payload = Oxide.netEvent(Int32(event), body)
        guard payload.count > 1_024 else { return try await transmit(.message, type, payload) }
        let id = Array(UUID().uuidString.lowercased().utf8)
        let header = try Wire.fieldVarint(1, Int64(Oxide.MT_NET_EVENT))
            + Wire.fieldVarint(2, Int64(payload.count)) + Wire.fieldBytes(3, id)
        try await transmit(.message, Oxide.MT_SEGMENTED_HEADER, header)
        for start in stride(from: 0, to: payload.count, by: 1_024) {
            let end = min(start + 1_024, payload.count)
            let body = try Wire.fieldBytes(1, Array(payload[start..<end])) + Wire.fieldBytes(2, id)
                + Wire.fieldVarint(3, end == payload.count ? 1 : 0)
            try await transmit(.message, Oxide.MT_SEGMENTED_BUFFER, body)
        }
    }

    private func transmit(_ channel: Channel, _ type: Int?, _ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        try await send(channel, type, bytes)
    }
}
