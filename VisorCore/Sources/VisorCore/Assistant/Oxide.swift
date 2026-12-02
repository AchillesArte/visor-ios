import Foundation

public enum Oxide {
    public static let SVC_ASSISTANT = 15
    public static let MT_PAIRED_DEVICE_ANDROID = 11
    public static let MT_INIT_MESSAGE_REQUEST = 1000
    public static let MT_INIT_MESSAGE_RESPONSE = 1001
    public static let MT_SEGMENTED_HEADER = 1002
    public static let MT_SEGMENTED_BUFFER = 1003
    public static let MT_NET_EVENT = 1010
    public static let MT_DEVICE_ACTIVE = 1016
    public static let MT_START_INTERACTION = 1023
    public static let MT_RUNNING_LOCALE = 1026
    public static let MT_INCOMING_NOTIFICATION_RESPONSE = 1027
    public static let MT_TIME_STRETCH_ENABLED = 1028
    public static let MT_NUM_OF_DEVICES_PAIRED = 1029
    public static let MT_AIR_RESOURCES_UNAVAILABLE = 1031
    public static let MT_AIR_RESOURCES_AVAILABLE = 1032
    public static let MT_TTS_BUFFER_CONFIG = 1033
    public static let MT_MMAI_ENABLED = 1036
    public static let MT_ASSISTANT_READY = 1037
    public static let MT_LIVE_MODE_AIR_RESOURCES_UNAVAILABLE = 1038
    public static let MT_LIVE_MODE_AIR_RESOURCES_AVAILABLE = 1039
    public static let MT_INIT_STREAM_REQUEST = 5000
    public static let MT_INIT_STREAM_RESPONSE = 5001
    public static let MT_STREAM_HEADER = 5002
    public static let MT_STREAM_AUDIO = 5003
    public static let MT_STREAM_STATUS = 5005
    public static let MT_STREAM_END = 6000
    public static let MT_STREAM_CONSUMED = 6001
    public static let MT_ENVELOPE = 9000
    public static let MT_ENVELOPE_ACK = 9001
    public static let EV_FINAL_TRANSCRIPTION = 52
    public static let EV_VOICE_ACTION_RESPONSE = 53
    public static let EV_ACTION_FULFILLMENT_REQUEST = 55
    public static let EV_FULFILLMENT_REQUEST = 57
    public static let EV_MWA_VOICE_INTERACTION_CLOSE_REQUEST = 59
    public static let EV_MWA_VOICE_INTERACTION_COMPLETE = 60
    public static let EV_PARTIAL_VOICE_INTERACTION_FULFILLMENT_RESPONSE = 61
    public static let EV_KEEP_MWA_ALIVE = 63
    public static let EV_MMAI_INTERACTION_REQUEST = 65
    public static let EV_ACTION_FULFILLMENT_RESPONSE = 67
    public static let EV_START_OF_USER_SPEECH = 71
    public static let EV_REMOTE_IMAGE_CAPTURE_REQUEST = 73
    public static let EV_REMOTE_IMAGE_CAPTURE_RESPONSE = 74
    public static let EV_LIVE_AI_STREAM_INITIATION_ACK = 261
    public static let EV_LIVE_AI_CLIENT_RECEIVED_FIRST_FRAME = 262
    public static let EV_SERVER_CONNECTION_STATUS = 263
    public static let EV_MWA_INTERACTION_CREATION_SUCCESS = 265
    public static let EV_SESSION_MODE_UPDATE_RESPONSE = 289
    public static let EV_FRAME_KEEP_ALIVE = 302
    public static let EV_FRAME_KEEP_ALIVE_RESPONSE = 304
    public static let EV_DEVICE_VOICE_STATE = 307
    public static let EV_WW_VERIFICATION_COMPLETE = 323
    public static let EV_SESSION_STATE_BROADCAST = 333
    public static let EV_START_REMOTE_INTERACTION = 337
    public static let EV_SESSION_STATE_UPDATE = 339
    public static let EV_ON_PHONE_UNDERSTANDING = 342
    public static let EV_REMOTE_INTERACTION_COMPLETE = 360
    public static let EV_TTS_START_INFO = 388
    public static let EV_TTS_END_INFO = 389
    public static let EV_KEEP_AIR_SESSION_ALIVE = 392
    public static let EV_EXTERNAL_TRANSCRIPTION_REQUEST = 341
    public static let EV_CARBON_CROSS_SURFACE = 396
    public static let EV_REMOTE_INTENT_REQUEST = 380
    public static let EV_REMOTE_INTENT_RESPONSE = 381
    public static let EV_MCP_REQUEST = 311
    public static let EV_MCP_RESPONSE = 312
    public static let EV_MCP_REQUEST_ACK = 387
    public static let REPLY_INTENT = "IN:GET_WEATHER"
    public static let SERVER_HOST = "prod.facebookvirtualassistant.com"
    private static let eventNames: [Int: String] = {
        guard let url = Bundle.module.url(forResource: "events", withExtension: "tsv"),
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [Int: String] = [:]
        for row in contents.split(whereSeparator: { $0.isNewline }) {
            let cells = row.split(separator: "\t", omittingEmptySubsequences: false)
            if cells.count == 2, let id = Int(cells[0]) { result[id] = String(cells[1]) }
        }
        return result
    }()

    public static func eventName(_ id: Int) -> String { eventNames[id] ?? "event \(id)" }

    public static func textQueryIntent(_ text: String) throws -> [UInt8] {
        try SnApp.intent("com.meta.smartglass.app.systemui.assistant.ACTION_TEXT_QUERY_OVERLAY", [SnApp.data("text_query", text)])
    }

    public static func netEvent(_ id: Int32, _ body: [UInt8]) -> [UInt8] {
        ThriftWriter().i32(1, id).str(2, body).bool(3, false).i64(4, Int64(body.count)).bool(11, false).done()
    }

    public static func serverHello(_ id: String, now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                                   uuid: () -> UUID = UUID.init) -> [(Int, [UInt8])] {
        let created = ThriftWriter().str(1, id).bool(2, true).bool(3, false)
            .str(4, uuid().uuidString.uppercased()).str(5, SERVER_HOST)
            .str(6, "ble").str(10, "\(now())-\(uuid().uuidString.lowercased())").bool(11, false).bool(13, true).bool(14, false)
        return [(EV_MWA_INTERACTION_CREATION_SUCCESS, created.done()),
                (EV_SERVER_CONNECTION_STATUS, ThriftWriter().str(1, id).bool(2, false).bool(3, false).i32(4, 1).bool(7, false).done()),
                (EV_SERVER_CONNECTION_STATUS, ThriftWriter().str(1, id).bool(2, true).bool(3, false).i32(4, 2).done())]
    }

    /// Assistant.kt envelope: echo the sequence on m0 before handling the inner message.
    public static func receiveEnvelope(_ payload: [UInt8], acknowledge: ([UInt8]) async throws -> Void,
                                       receive: (Int, [UInt8]) async -> Void) async throws {
        let fields = try Wire.parse(payload)
        if fields.has(1) { try await acknowledge(Wire.fieldVarint(1, fields.varint(1))) }
        await receive(Int(fields.varint(2)), fields.bytes(3))
    }

    /// Read the device classification separately from the speech transcript (Assistant.kt fulfillmentRequest).
    public static func fulfillmentIntent(_ fields: ThriftStruct) -> String? {
        if case .string(let direct) = fields[23], !direct.isEmpty { return direct }
        let nlu: ThriftStruct
        if case .structure(let value) = fields[55], value.count > 0 { nlu = value }
        else if case .structure(let understanding) = fields[2],
                case .structure(let result) = understanding[2],
                case .structure(let value) = result[2] { nlu = value }
        else { return nil }
        if case .string(let name) = nlu[1], !name.isEmpty { return name }
        return nil
    }

    public static func parseNetEvent(_ blob: [UInt8]) throws -> (id: Int32, body: [UInt8]) {
        let fields = try Thrift.loads(blob)
        let id: Int32
        if case .int(let n) = fields[1] { id = Int32(truncatingIfNeeded: n) } else { id = -1 }
        var body = bytes(fields[2])
        if fields[3] == .bool(true), !body.isEmpty, let unpacked = try? OxideInflater.decode(body) { body = unpacked }
        return (id, body)
    }

    private static func bytes(_ value: ThriftValue?) -> [UInt8] {
        switch value {
        case .binary(let b): return b
        case .string(let s): return Array(s.utf8)
        default: return []
        }
    }

    private static func field(_ value: ThriftValue?, _ id: Int) -> ThriftValue? {
        if case .structure(let fields) = value { return fields[id] }
        return nil
    }

    public static func varm(_ interactionID: String, transcript: String, text: String, onGlasses: Bool = false,
                            voiceID: String? = nil, card: Bool = false) throws -> [UInt8] {
        guard let url = Bundle.module.url(forResource: "varm_template", withExtension: "bin") else {
            throw ProtocolError.format("varm_template.bin is missing")
        }
        let raw = Array(try Data(contentsOf: url)), fields = try Thrift.loads(raw)
        let server = fields[1]
        let oldID = String(decoding: bytes(fields[8]), as: UTF8.self)
        var mapping = [oldID: Array(interactionID.utf8)]
        func replace(_ field: ThriftValue?, _ replacement: String) {
            let key = String(decoding: bytes(field), as: UTF8.self)
            if !key.isEmpty { mapping[key] = Array(replacement.utf8) }
        }
        replace(field(field(server, 2), 1), transcript.isEmpty ? text : transcript)
        if case .list(let answers) = field(server, 3) { replace(field(field(answers.first, 2), 1), text) }
        if onGlasses, let voiceID, !voiceID.isEmpty { replace(fields[13], voiceID) }
        var result = try Thrift.replaceStrings(raw, mapping)
        if onGlasses {
            result = try Thrift.setBool(result, 6, false)
            result = try Thrift.setBool(result, 14, false)
        }
        return card ? try Thrift.setBool(result, 24, true) : result
    }

    public static func answerCard(_ text: String) -> String {
        let simple = ThriftWriter().str(1, text).done()
        let duration = min(30_000, 8_000 + 60 * Int64(text.utf16.count))
        let template = ThriftWriter().i32(1, 0).str(2, simple).str(9, text).i64(10, duration).done()
        return Data(template).base64EncodedString()
    }

    public static func interactionComplete(_ id: String, text: String, expectsAnswer: Bool = false,
                                           followUp: Bool = false, card: String? = nil, streamed: Bool = false) -> [UInt8] {
        let result = ThriftWriter().str(1, text).i32(2, 1).bool(3, expectsAnswer).bool(4, false)
            .bool(7, streamed).bool(8, streamed).bool(11, followUp)
        if let card {
            let ux = ThriftWriter().listOfBinaries(1, [Array(card.utf8)]).str(2, id).done()
            result.structure(27, ux)
        }
        return ThriftWriter().str(1, id).i32(2, 1000).str(3, "").structure(4, result.done()).done()
    }
}
