import Foundation
import SwiftUI
import VisorCore

@MainActor
final class PhoneAssistant: ObservableObject, Responder {
    let vision = PhoneVision()
    let focus = PhoneVoiceFocus()
    @Published var enabled = true {
        didSet {
            if !enabled { cancelPending() }
            guard let mux, registered else { return }
            Task { try? await resources(mux) }
        }
    }
    @Published private(set) var status = "Waiting for glasses"
    @Published private(set) var turns: [String] = []
    private weak var mux: DataXConnection?
    private var message = 0, stream = 0
    private var client = "", session = ""
    private var answerGeneration = UUID()
    private var pending: Task<Void, Never>?
    private var interaction = "", audioStream = ""
    private var mic = GlassesMicrophone()
    private var micPackets: [[UInt8]] = []
    private var micBytes = 0
    private var endAudio = Deferred<Bool>()
    private var registered = false
    private var seen: [String] = []
    private var segments: [String: (Int, Int, [UInt8])] = [:]

    func attach(_ connection: GlassesConnection) {
        connection.submit { [weak self] mux in await self?.open(mux) }
    }

    private func open(_ connection: DataXConnection) async {
        guard mux !== connection else { return }
        reset()
        mux = connection
        client = UUID().uuidString.lowercased()
        session = UUID().uuidString.lowercased()
        message = connection.openChannel(Oxide.SVC_ASSISTANT)
        status = "Registering assistant"
        do { try await initialise(connection, id: message, suffix: "m0", type: Oxide.MT_INIT_MESSAGE_REQUEST) }
        catch { status = "Assistant registration failed." }
    }

    private func clearMic() {
        endAudio.complete(false)
        endAudio = Deferred()
        mic = GlassesMicrophone()
        micPackets.removeAll()
        micBytes = 0
    }

    private func initialise(_ mux: DataXConnection, id: Int, suffix: String, type: Int) async throws {
        let payload = try Wire.fieldString(1, session) + Wire.fieldString(2, client)
            + Wire.fieldString(3, client + "-" + suffix) + Wire.fieldVarint(4, 2)
        try await mux.send(id, payload, messageType: type, serviceId: Oxide.SVC_ASSISTANT)
    }

    private func cancelPending() {
        answerGeneration = UUID()
        pending?.cancel()
        pending = nil
    }

    func reset() {
        cancelPending()
        clearMic()
        mux = nil
        registered = false
        message = 0
        stream = 0
        interaction = ""
        audioStream = ""
        seen.removeAll()
        segments.removeAll()
        status = "Waiting for glasses"
    }

    private func resources(_ mux: DataXConnection) async throws {
        let token = try Wire.fieldString(1, UUID().uuidString.lowercased())
        let types = enabled ? [Oxide.MT_LIVE_MODE_AIR_RESOURCES_AVAILABLE, Oxide.MT_AIR_RESOURCES_AVAILABLE]
            : [Oxide.MT_LIVE_MODE_AIR_RESOURCES_UNAVAILABLE, Oxide.MT_AIR_RESOURCES_UNAVAILABLE]
        for type in types { try await mux.send(message, token, messageType: type) }
    }

    private func announce(_ mux: DataXConnection) async throws {
        let token = try Wire.fieldString(1, client)
        for (type, bytes) in [(Oxide.MT_PAIRED_DEVICE_ANDROID, token), (Oxide.MT_AIR_RESOURCES_UNAVAILABLE, token),
                              (Oxide.MT_LIVE_MODE_AIR_RESOURCES_UNAVAILABLE, token), (Oxide.MT_DEVICE_ACTIVE, []),
                              (Oxide.MT_NUM_OF_DEVICES_PAIRED, Array("1".utf8))] {
            try await mux.send(message, bytes, messageType: type)
        }
        try await resources(mux)
        let first = ThriftWriter().str(1, session).i32(2, 1).i32(3, 0).done()
        for (event, bytes) in Oxide.serverHello(session) + [(Oxide.EV_LIVE_AI_CLIENT_RECEIVED_FIRST_FRAME, first)] {
            try await send(event, bytes, mux)
        }
        registered = true
        status = "Ready"
    }

    func respond(_ packet: DataXMessage, _ connection: DataXConnection) async throws {
        guard connection === mux else { return }
        let type = packet.info.messageType
        switch type {
        case Oxide.MT_INIT_MESSAGE_RESPONSE where stream == 0:
            stream = connection.openChannel(Oxide.SVC_ASSISTANT)
            try await initialise(connection, id: stream, suffix: "s0", type: Oxide.MT_INIT_STREAM_REQUEST)
        case Oxide.MT_INIT_STREAM_RESPONSE: try await announce(connection)
        case Oxide.MT_STREAM_HEADER:
            let fields = try Wire.parse(packet.payload)
            clearMic()
            audioStream = String(decoding: fields.bytes(1), as: UTF8.self)
            interaction = String(decoding: fields.bytes(2), as: UTF8.self)
        case Oxide.MT_STREAM_AUDIO, 0:
            guard enabled, !interaction.isEmpty, !endAudio.isCompleted else { return }
            micBytes += packet.payload.count
            guard micBytes <= 512000 else { endAudio.complete(false); return }
            mic.receive(packet.payload) { bytes, _ in micPackets.append(bytes) }
        case Oxide.MT_STREAM_END:
            endAudio.complete(mic.firstMalformedChunk == nil)
        case Oxide.MT_ENVELOPE:
            try await Oxide.receiveEnvelope(packet.payload, acknowledge: { bytes in
                try await connection.send(self.message, bytes, messageType: Oxide.MT_ENVELOPE_ACK)
            }, receive: { type, bytes in await self.inner(type, bytes, connection) })
        default: await inner(type, packet.payload, connection)
        }
    }

    private func inner(_ type: Int, _ bytes: [UInt8], _ connection: DataXConnection) async {
        if type == Oxide.MT_SEGMENTED_HEADER || type == Oxide.MT_SEGMENTED_BUFFER {
            guard let f = try? Wire.parse(bytes) else { return }
            if type == Oxide.MT_SEGMENTED_HEADER {
                let size = f.varint(2)
                if (1...524288).contains(size), segments.count < 4 {
                    segments[String(decoding: f.bytes(3), as: UTF8.self)] = (Int(truncatingIfNeeded: f.varint(1)), Int(size), [])
                }
            } else {
                let id = String(decoding: f.bytes(2), as: UTF8.self)
                guard var part = segments.removeValue(forKey: id) else { return }
                part.2 += f.bytes(1)
                guard part.2.count <= part.1 else { return }
                if f.varint(3) == 0 { segments[id] = part }
                else if part.2.count == part.1 { await inner(part.0, part.2, connection) }
            }
            return
        }
        guard enabled, type == Oxide.MT_NET_EVENT, let event = try? Oxide.parseNetEvent(bytes),
              let f = try? Thrift.loads(event.body) else { return }
        let id = text(f[1])
        switch Int(event.id) {
        case Oxide.EV_SESSION_MODE_UPDATE_RESPONSE where f[2] != .int(2):
            try? await send(Oxide.EV_START_OF_USER_SPEECH, ThriftWriter().str(1, id).done(), connection)
        case Oxide.EV_ACTION_FULFILLMENT_REQUEST:
            if case .structure(let action) = f[1] {
                try? await send(Oxide.EV_ACTION_FULFILLMENT_RESPONSE, ThriftWriter().str(1, text(action[1])).bool(2, true).done(), connection)
            }
        case Oxide.EV_SESSION_STATE_UPDATE:
            let mirror = ThriftWriter()
            for entry in f.entries.sorted(by: { $0.key < $1.key }) {
                if case .int(let state) = entry.value { mirror.i32(entry.key, Int32(truncatingIfNeeded: state)) }
            }
            try? await send(Oxide.EV_SESSION_STATE_BROADCAST, mirror.done(), connection)
        case Oxide.EV_FULFILLMENT_REQUEST:
            guard pending == nil, !id.isEmpty, !seen.contains(id),
                  !["IN:START_LIVE_AI", "IN:WAKE_WORD"].contains(Oxide.fulfillmentIntent(f) ?? "") else { return }
            var words = ""
            if case .structure(let nlu) = f[2], case .structure(let speech) = nlu[1] { words = text(speech[1]) }
            let streamID = text(f[8]).isEmpty && interaction == id ? audioStream : text(f[8])
            seen.append(id)
            if seen.count > 32 { seen.removeFirst() }
            let m = message, s = stream
            let output = AssistantReply { channel, type, bytes in
                try await connection.send(channel == .message ? m : s, bytes, messageType: type)
            }
            pending = Task { await answer(words, id: id, stream: streamID, simple: f[30] != .bool(false), output: output) }
        default: break
        }
    }

    private func send(_ event: Int, _ bytes: [UInt8], _ mux: DataXConnection) async throws {
        try await mux.send(message, Oxide.netEvent(Int32(event), bytes), messageType: Oxide.MT_NET_EVENT)
    }

    private func answer(_ deviceWords: String, id: String, stream: String, simple: Bool, output: AssistantReply) async {
        guard !Task.isCancelled else { return }
        let generation = UUID()
        answerGeneration = generation
        let background = AnswerBackgroundTime { [weak self] in
            guard let self, self.answerGeneration == generation else { return }
            self.pending?.cancel()
            self.pending = nil
            self.status = "Background time expired. Ask again."
        }
        defer { background.end() }
        let keepAlive = Task {
            var seq: Int32 = 1
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(3))
                try await output.awaitingResponse(seq)
                seq &+= 1
            }
        }
        defer { keepAlive.cancel(); if !Task.isCancelled { pending = nil } }
        status = "Answering"
        do {
            var words = deviceWords.trimmingCharacters(in: .whitespacesAndNewlines)
            if words.isEmpty {
                let end = endAudio
                guard interaction == id,
                      try await withTimeoutOrNil(8000, { try await end.await() }) == true,
                      interaction == id else { throw PhoneError("The glasses sent incomplete microphone audio.") }
                words = try await PhoneRecognition.transcribe(micPackets)
            }
            words = words.replacingOccurrences(of: #"^\s*hey\s+meta\b[\s,.!?-]*"#, with: "", options: [.regularExpression, .caseInsensitive])
            guard !words.isEmpty else { throw PhoneError("No question was recognised.") }
            let answer: String
            if let local = try await focus.answer(words) { answer = local }
            else if let visual = try await vision.answer(words) { answer = visual }
            else { answer = try await ChatGptSession.shared.ask(words) }
            try Task.checkCancellation()
            let speech = try await PhoneSpeech.encode(String(answer.prefix(1000)))
            try Task.checkCancellation()
            keepAlive.cancel()
            try await output.speak(id: id, streamID: stream, transcript: words, text: answer, packets: speech, simplified: simple)
            turns.insert(words + "\n" + answer, at: 0)
            if turns.count > 12 { turns.removeLast() }
            status = "Ready"
        } catch {
            if !Task.isCancelled {
                status = (error as? PhoneError)?.localizedDescription ?? "Could not complete the spoken reply."
                try? await output.end(id: id)
            }
        }
    }

    private func text(_ value: ThriftValue?) -> String {
        switch value {
        case .string(let s): return s
        case .binary(let bytes): return String(decoding: bytes, as: UTF8.self)
        default: return ""
        }
    }
}
