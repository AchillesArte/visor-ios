/// Meta's device access toolkit on an app-scope link: the session on svc7009, then the toolkit app on svc6500.
/// Ported from core/protocol/Dat.kt.
@inline(__always) private func int32(_ v: Int64) -> Int { Int(Int32(truncatingIfNeeded: v)) }
@inline(__always) private func long(_ v: Int) -> Int64 { Int64(Int32(truncatingIfNeeded: v)) }
/// Kotlin `ByteArray.decodeToString()`: malformed UTF-8 becomes U+FFFD.
@inline(__always) private func text(_ b: [UInt8]) -> String { kotlinDecodeToString(b) }

public enum Dat {
    public static let SESSION_SERVICE = 7009
    public static let DWA_SERVICE = 6500

    // svc7009 message types.
    public static let SESSION_START_REQUEST = 1
    public static let SESSION_START_RESPONSE = 2
    public static let SESSION_STOP_REQUEST = 3
    public static let SESSION_STOP_RESPONSE = 4
    public static let SESSION_STOP = 5
    public static let SESSION_PAUSE = 6
    public static let SESSION_RESUME = 7

    // SessionStartResponse status.
    public static let START_OK = 0
    public static let START_UNAUTHORIZED = 1
    public static let START_DEVICE_UNAVAILABLE = 2
    public static let START_SDK_TOO_OLD = 3

    // SessionStartResponse launch status of the toolkit app.
    public static let DWA_LAUNCHED = 1
    public static let DWA_NOT_REQUESTED = 2
    public static let DWA_LAUNCH_FAILED = 4

    private static let PLATFORM_ANDROID: Int64 = 2

    /// SessionStartRequest {1 app_id, 2 session_id, 3 session_name, 4 is_dev_mode, 5 uses_dam, 7 platform, 8 sdk_version}.
    public static func sessionStart(appId: String, sessionId: String, name: String, sdkVersion: String,
                                    usesDam: Bool = true) throws -> [UInt8] {
        try Wire.fieldString(1, appId) + Wire.fieldString(2, sessionId) + Wire.fieldString(3, name)
            + Wire.fieldVarint(4, 1) + (usesDam ? Wire.fieldVarint(5, 1) : [])
            + Wire.fieldVarint(7, PLATFORM_ANDROID) + Wire.fieldString(8, sdkVersion)
    }

    /// SessionStartResponse {1 status, 2 session_id, 3 dwa_version_name, 4 dwa_version_code, 5 dwa_launch, 6 compatibility}.
    public struct SessionStarted: Equatable {
        public let status: Int
        public let sessionId: String
        public let dwaVersion: String
        public let dwaLaunch: Int
        public let compatibility: Int
    }

    public static func sessionStarted(_ payload: [UInt8]) throws -> SessionStarted {
        let f = try Wire.parse(payload)
        return SessionStarted(status: int32(f.varint(1)), sessionId: text(f.bytes(2)), dwaVersion: text(f.bytes(3)),
                              dwaLaunch: int32(f.varint(5)), compatibility: int32(f.varint(6)))
    }

    /// SessionStopRequest {1 session_id, 2 is_dev_mode}.
    public static func sessionStop(sessionId: String) throws -> [UInt8] {
        try Wire.fieldString(1, sessionId) + Wire.fieldVarint(2, 1)
    }

    /// A gesture the glasses forward during a session: SessionInput {1 source, 2 gesture, 3 actuator, 4 timestamp_ms}.
    public static let SESSION_INPUT = 1
    public static let INPUT_EMG = 1
    public static let INPUT_CAPTOUCH = 2

    public struct SessionInput: Equatable {
        public let source: Int
        public let gesture: Int
        public let actuator: Int
        public let timeMs: Int64
    }

    public static func sessionInput(_ payload: [UInt8]) throws -> SessionInput {
        let f = try Wire.parse(payload)
        return SessionInput(source: int32(f.varint(1)), gesture: int32(f.varint(2)), actuator: int32(f.varint(3)),
                            timeMs: f.varint(4))
    }

    // svc6500 message types.
    public static let REQUEST = 1
    public static let RESPONSE = 2
    public static let EVENT = 3

    // Capabilities.
    public static let DISPLAY = 1
    public static let STREAM = 2
    public static let CAPTURE = 3
    public static let SPEECH = 4
    public static let IMU = 5
    public static let INPUT = 6

    // DwaApiResponse status.
    public static let STATUS_OK = 1
    public static let STATUS_ERROR = 2
    public static let STATUS_UNSUPPORTED = 3

    private static let PROTOCOL_VERSION: Int64 = 1
    /// A capability payload over this goes in pieces: fragments first, then the request with the last piece.
    private static let FRAGMENT_BYTES = 15_000

    /// DwaRequestBody {1 capability_query}.
    public static func capabilityQuery() throws -> [UInt8] { try Wire.fieldBytes(1, []) }

    /// DwaRequestBody {2 add_capability {1 capability}}.
    public static func addCapability(_ capability: Int) throws -> [UInt8] {
        try Wire.fieldBytes(2, Wire.fieldVarint(1, long(capability)))
    }

    /// DwaRequestBody {3 remove_capability {1 capability}}.
    public static func removeCapability(_ capability: Int) throws -> [UInt8] {
        try Wire.fieldBytes(3, Wire.fieldVarint(1, long(capability)))
    }

    /// DwaRequest {1 header {1 protocol_version, 2 message_id, 3 capability, 4 timestamp_ms}, 2 body}, each a type
    /// `REQUEST` message. `payload` is the capability's own request (body field 4), or nil for a body made by
    /// `capabilityQuery`, `addCapability` or `removeCapability`.
    public static func requests(messageId: String, capability: Int, body: [UInt8]?, payload: [UInt8]?,
                                nowMs: Int64) throws -> [[UInt8]] {
        let header = try Wire.fieldBytes(1,
            Wire.fieldVarint(1, PROTOCOL_VERSION) + Wire.fieldString(2, messageId)
                + Wire.fieldVarint(3, long(capability)) + Wire.fieldVarint(4, nowMs))
        guard let payload else { return [try header + Wire.fieldBytes(2, body ?? [])] }
        var pieces: [[UInt8]] = stride(from: 0, to: payload.count, by: FRAGMENT_BYTES).map {
            Array(payload[$0..<min($0 + FRAGMENT_BYTES, payload.count)])
        }
        if pieces.isEmpty { pieces = [[]] }
        var out: [[UInt8]] = []
        for piece in pieces.dropLast() { out.append(try Wire.fieldBytes(3, Wire.fieldBytes(1, piece))) }
        out.append(try header + Wire.fieldBytes(2, Wire.fieldBytes(4, pieces.last!)))
        return out
    }

    /// DwaApiResponse {2 request_message_id, 3 capability, 5 status, 6 error {1 code, 2 message, 3 recoverable},
    /// 7 add_capability {1 active}, 11 capability_denied {1 reason}, 12 capability_response_payload}.
    public struct Response: Equatable {
        public let requestId: String
        public let capability: Int
        public let status: Int
        public let error: String?
        public let active: Bool?
        public let denied: String?
        public let payload: [UInt8]?
    }

    public static func response(_ payload: [UInt8]) throws -> Response {
        let f = try Wire.parse(payload)
        var error: String? = nil
        if f.has(6) { let e = try Wire.parse(f.bytes(6)); error = "\(e.varint(1)): \(text(e.bytes(2)))" }
        let requestId = text(f.bytes(2))
        let active: Bool? = f.has(7) ? try Wire.parse(f.bytes(7)).varint(1) != 0 : nil
        let denied: String? = f.has(11) ? text(try Wire.parse(f.bytes(11)).bytes(1)) : nil
        return Response(requestId: requestId, capability: int32(f.varint(3)), status: int32(f.varint(5)), error: error,
                        active: active, denied: denied, payload: f.has(12) ? f.bytes(12) : nil)
    }

    /// DwaEvent {2 capability, 5 forced_shutdown {1 reason}, 6 capability_event_payload, 7 heartbeat}.
    public struct Event: Equatable {
        public let capability: Int
        public let payload: [UInt8]?
        public let shutdown: String?
        public let heartbeat: Bool
    }

    public static func event(_ payload: [UInt8]) throws -> Event {
        let f = try Wire.parse(payload)
        let shutdown: String? = f.has(5) ? text(try Wire.parse(f.bytes(5)).bytes(1)) : nil
        return Event(capability: int32(f.varint(2)), payload: f.has(6) ? f.bytes(6) : nil, shutdown: shutdown,
                     heartbeat: f.has(7))
    }

    /// DisplayRequestPayload {3 display_content {4 payload}}: a gzipped Bloks layout for the toolkit app to draw.
    public static func displayContent(_ bloks: [UInt8]) throws -> [UInt8] { try Wire.fieldBytes(3, Wire.fieldBytes(4, bloks)) }

    /// DisplayRequestPayload {8 display_clear}.
    public static func displayClear() throws -> [UInt8] { try Wire.fieldBytes(8, []) }

    /// DisplayRequestPayload {4 video_view {1 uri}}.
    public static func videoView(_ url: String) throws -> [UInt8] { try Wire.fieldBytes(4, Wire.fieldString(1, url)) }

    /// DisplayRequestPayload {7 video_stop}.
    public static func videoStop() throws -> [UInt8] { try Wire.fieldBytes(7, []) }

    // VideoPlaybackEvent types.
    public static let VIDEO_STARTED = 1
    public static let VIDEO_ENDED = 2
    public static let VIDEO_STOPPED = 3
    public static let VIDEO_ERROR = 4

    /// DisplayEventPayload {2 video_event {1 type, 2 error}}: (type, error), or nil for another event.
    public static func videoEvent(_ eventPayload: [UInt8]) throws -> (type: Int, error: Int)? {
        let top = try Wire.parse(eventPayload)
        guard top.has(2) else { return nil }
        let f = try Wire.parse(top.bytes(2))
        return (int32(f.varint(1)), int32(f.varint(2)))
    }

    /// The id of a click in DisplayEventPayload {1 display_event {1 click {1 identifier}}}, or nil.
    public static func displayClick(_ eventPayload: [UInt8]) throws -> String? {
        let top = try Wire.parse(eventPayload)
        guard top.has(1) else { return nil }
        let event = try Wire.parse(top.bytes(1))
        guard event.has(1) else { return nil }
        return text(try Wire.parse(event.bytes(1)).bytes(1))
    }

    /// True for DisplayEventPayload {1 display_event {2 back}}.
    public static func displayBack(_ eventPayload: [UInt8]) throws -> Bool {
        let top = try Wire.parse(eventPayload)
        guard top.has(1) else { return false }
        return try Wire.parse(top.bytes(1)).has(2)
    }

    // The input capability's sources.
    public static let NAV_TOUCHPAD = 1
    public static let NAV_BAND = 2
    public static let NAV_CAPTURE_BUTTON = 3
    public static let NAV_ACTION_BUTTON = 4
    public static let NAV_BAND_DRAG = 5

    /// InputRequestPayload {1 input_start {1 packed sources, 2 consume_back}}.
    public static func inputStart(sources: [Int], consumeBack: Bool) throws -> [UInt8] {
        var packed: [UInt8] = []
        for s in sources { packed += try Wire.encodeVarint(long(s)) }
        return try Wire.fieldBytes(1, Wire.fieldBytes(1, packed) + Wire.fieldVarint(2, consumeBack ? 1 : 0))
    }

    /// One InputEvent {1 source, 2 timestamp_ms, one of 3 nav, 4 select, 5 back, 6 button, 7 capture, 8 drag}.
    public struct Navigation: Equatable {
        public let source: Int
        public let timeMs: Int64
        public let kind: Int
        public var direction = 0
        public var dragAction = 0
        public var x: Float = 0
        public var y: Float = 0
        public var dx: Float = 0
        public var dy: Float = 0
    }

    public static let NAV = 3
    public static let SELECT = 4
    public static let BACK = 5
    public static let DRAG = 8

    /// InputEventPayload {1 input_data {1 repeated InputEvent}}.
    public static func navigation(_ eventPayload: [UInt8]) throws -> [Navigation] {
        let top = try Wire.parse(eventPayload)
        guard top.has(1) else { return [] }
        return try Wire.parse(top.bytes(1)).repeatedBytes(1).map { raw in
            let e = try Wire.parse(raw)
            let kind = [NAV, SELECT, BACK, 6, 7, DRAG].first(where: e.has) ?? 0
            var n = Navigation(source: int32(e.varint(1)), timeMs: e.varint(2), kind: kind)
            guard kind != 0 else { return n }
            let body = try Wire.parse(e.bytes(kind))
            if kind == NAV { n.direction = int32(body.varint(1)) }
            if kind == DRAG {
                n.dragAction = int32(body.varint(1))
                n.x = body.float(2); n.y = body.float(3); n.dx = body.float(4); n.dy = body.float(5)
            }
            return n
        }
    }

    /// SpeechRequestPayload {1 speech_start {}}.
    public static func speechStart() throws -> [UInt8] { try Wire.fieldBytes(1, []) }

    /// SpeechRequestPayload {2 speech_stop {}}.
    public static func speechStop() throws -> [UInt8] { try Wire.fieldBytes(2, []) }

    /// The language speech_start answered, from SpeechResponsePayload {1 speech_start {1 started, 2 locale}}.
    public static func speechLocale(_ responsePayload: [UInt8]?) throws -> String? {
        guard let responsePayload else { return nil }
        let top = try Wire.parse(responsePayload)
        guard top.has(1) else { return nil }
        let locale = text(try Wire.parse(top.bytes(1)).bytes(2))
        return locale.isEmpty ? nil : locale
    }

    /// SpeechEventPayload {1 speech_event {1 transcription {1 text, 2 is_final, 3 confidence}, 2 error {1 code,
    /// 2 message}, 3 completion {}}}.
    public struct Speech: Equatable {
        public let text: String?
        public let final: Bool
        public let confidence: Float
        public let error: String?
        public let done: Bool
    }

    private static let LEGACY_COMPLETION = -2

    public static func speech(_ eventPayload: [UInt8]) throws -> Speech? {
        let top = try Wire.parse(eventPayload)
        guard top.has(1) else { return nil }
        let event = try Wire.parse(top.bytes(1))
        if event.has(1) {
            let t = try Wire.parse(event.bytes(1))
            return Speech(text: text(t.bytes(1)), final: t.varint(2) != 0, confidence: t.float(3), error: nil, done: false)
        }
        if event.has(2) {
            // Older firmware ends an utterance with error -2, as DAT reads it.
            let e = try Wire.parse(event.bytes(2))
            let code = int32(e.varint(1))
            if code == LEGACY_COMPLETION { return Speech(text: nil, final: false, confidence: 0, error: nil, done: true) }
            return Speech(text: nil, final: false, confidence: 0, error: "\(code): \(text(e.bytes(2)))", done: false)
        }
        if event.has(3) { return Speech(text: nil, final: false, confidence: 0, error: nil, done: true) }
        return nil
    }

    /// The IMU's rates, in Hz, in the order of their enum: 5 Hz is 1.
    public static let MOTION_RATES = [5, 10, 15, 24, 30, 60]

    /// MotionRequestPayload {1 motion_start {1 sampling_rate}}.
    public static func motionStart(rateHz: Int) throws -> [UInt8] {
        guard let i = MOTION_RATES.firstIndex(of: rateHz) else {
            throw ProtocolError.invalidArgument("no IMU rate of \(rateHz) Hz")
        }
        return try Wire.fieldBytes(1, Wire.fieldVarint(1, Int64(i + 1)))
    }

    /// MotionRequestPayload {2 motion_stop}.
    public static func motionStop() throws -> [UInt8] { try Wire.fieldBytes(2, []) }

    public struct Vector: Equatable { public let x: Float, y: Float, z: Float }
    public struct Rotation: Equatable { public let x: Float, y: Float, z: Float, w: Float }

    /// MotionSample {1 timestamp_ns, 2 accelerometer, 3 gyroscope, 4 magnetometer, 5 orientation, 6 source (2 band)}.
    public struct Sample: Equatable {
        public let timeNs: Int64
        public let accelerometer: Vector?
        public let gyroscope: Vector?
        public let magnetometer: Vector?
        public let orientation: Rotation?
        public let band: Bool
    }

    /// The samples of a MotionEventPayload {1 imu_data {1 repeated MotionSample}}.
    public static func motionSamples(_ eventPayload: [UInt8]) throws -> [Sample] {
        let top = try Wire.parse(eventPayload)
        guard top.has(1) else { return [] }
        return try Wire.parse(top.bytes(1)).repeatedBytes(1).map { raw in
            let s = try Wire.parse(raw)
            func vector(_ fn: Int) throws -> Vector? {
                guard s.has(fn) else { return nil }
                let v = try Wire.parse(s.bytes(fn))
                return Vector(x: v.float(1), y: v.float(2), z: v.float(3))
            }
            // Kotlin evaluates accelerometer, gyroscope, magnetometer, orientation in that order.
            let acc = try vector(2), gyro = try vector(3), mag = try vector(4)
            var orientation: Rotation? = nil
            if s.has(5) {
                let q = try Wire.parse(s.bytes(5))
                orientation = Rotation(x: q.float(1), y: q.float(2), z: q.float(3), w: q.float(4))
            }
            return Sample(timeNs: s.varint(1), accelerometer: acc, gyroscope: gyro, magnetometer: mag,
                          orientation: orientation, band: s.varint(6) == 2)
        }
    }
}
