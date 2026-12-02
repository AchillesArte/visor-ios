import Foundation

// Ported from core/connection/Status.kt: svc28, smartglasses_appmanager. Device state pushes, and SnApp's
// StartApp, StopApp and SNIntent.

public let SVC_STATUS = 28
public let MT_INIT = 1000
public let SUBSCRIPTION_DEVICE_STATE: Int64 = 1

// Service ids core/connection names from core/protocol's Constants.kt.
public let SVC_AIRSHIP = 20
public let SVC_TRANSLATION = 72
public let SVC_MEDIA_STREAMING_CONTROL = 51350

/// Every svc28 type the Display knows. Any other non-zero type kills its system process (an NPE in the svc28 parser).
public let DISPLAY_STATUS_TYPES: Set<Int> = {
    var s: Set<Int> = [0, 1000, 1001, 2100, 2101, 2300, 2301, 2600, 2601, 2603, 2700, 2800, 2801]
    for r in [2000...2045, 2050...2052, 2200...2207, 2400...2402, 2500...2503, 2900...2903, 3000...3002] { s.formUnion(r) }
    return s
}()

/// Every svc28 type that carries a DeviceState. 2005 is the snapshot; the rest name one field.
private let DEVICE_STATE_TYPES: Set<Int> = Set(2005...2037).union(2039...2044)
private let MT_DEVICE_STATE_START = 2005

private let CHARGE_STATE: [Int64: String] = [0: "NO_DATA", 1: "CHARGING", 2: "CHARGING_FULL", 3: "CHARGING_LOW", 4: "NOT_CHARGING"]
private let CHARGING_STATES: Set<String> = ["CHARGING", "CHARGING_FULL", "CHARGING_LOW"]
private let BATTERY_HEALTH: [Int64: String] = [0: "UNKNOWN", 1: "NORMAL", 2: "WARNING", 3: "CRITICAL", 4: "SHUTDOWN", 5: "EMERGENCY_SHUTDOWN"]
private let MOUNT_STATE: [Int64: String] = [0: "NONE", 1: "DON", 2: "DOFF"]
public let CAMERA_PHOTO_STARTED = "CAPTURE_PHOTO_STARTED"
public let CAMERA_VIDEO_STARTED = "CAPTURE_VIDEO_STARTED"
public let HINGE_CLOSED = "CLOSED"
private let CAMERA_STATE: [Int64: String] = [
    0: "NO_STATE", 1: CAMERA_PHOTO_STARTED, 2: CAMERA_VIDEO_STARTED,
    3: "CAPTURE_COMPLETED", 4: "CAPTURE_FAILED", 5: "CAPTURE_READY", 6: "CAMERA_FAILING",
    7: "CAPTURE_PREVIEW_STARTED", 8: "CAPTURE_PREVIEW_PHOTO_STARTED",
    9: "CAPTURE_PREVIEW_VIDEO_STARTED", 10: "CAPTURE_READY_PREVIEW_ON",
]
private let HINGE: [Int64: String] = [0: "UNKNOWN", 1: "OPEN", 2: HINGE_CLOSED]
private let THERMAL_HEALTH: [Int64: String] = [0: "UNKNOWN", 1: "NORMAL", 2: "LIGHT", 3: "MODERATE", 4: "SEVERE", 5: "CRITICAL", 6: "SHUTDOWN"]
private let VOLUME_STREAM: [Int64: String] = [0: "UNKNOWN", 1: "MEDIA", 2: "TELEPHONY", 3: "CURRENT"]
private let ASSISTANT_ATTENTION: [Int64: String] = [
    0: "UNKNOWN", 1: "IDLE", 2: "WAKE", 3: "LISTENING", 4: "PROCESSING", 5: "RESPONDING", 6: "LONG_RUNNING_SESSION_ACTIVATED",
]
private let CASE_PLATFORM: [Int64: String] = [
    0: "UNKNOWN", 1: "CABO", 2: "LYNX", 3: "BORA", 4: "RIO", 5: "BORACAY", 6: "BATAN",
    7: "ORCA", 8: "TIGERFISH", 9: "BRANZINO", 10: "BORA_ULC", 11: "ORCA_ULC", 16: "SHALE",
    17: "FUJI", 18: "RAPTOR", 19: "TOPAZ", 20: "BLUEFIN", 21: "BIGEYE", 253: "COCOS",
]

private func name(_ table: [Int64: String], _ value: Int64) -> String { table[value] ?? "UNKNOWN_\(value)" }

public struct Battery: Equatable {
    public var percent: Int64
    public var charging: Bool
    public var chargeState: String
    public var health: String
    public var volts: Double
    public var temperatureC: Double
}

/// What the glasses know about their charging case.
public struct CaseBattery: Equatable {
    public var known: Bool
    public var present: Bool
    public var level: Int32
    public var scale: Int64
    public var percent: Int32?
    public var charging: Bool
    public var health: String
    public var serial: String?
    public var firmware: String?
    public var platform: String
    public var incompatibleCharger: Bool
    public var liquidDetected: Bool
}

public struct Led: Equatable {
    public var ledOk: Bool
    public var privacyLedOk: Bool
    public var ledActive: Bool
    public var privacyLedActive: Bool
}

public struct Thermal: Equatable {
    public var health: String
    /// As pushed. The unit has not been pinned down on hardware, so it is not converted.
    public var temperature: Int64
    public var throttling: Bool
    public var throttleReason: Int64
}

public struct Storage: Equatable {
    public var freeMb: Int64
    public var totalMb: Int64
}

public struct Volume: Equatable {
    public var level: Int64
    public var percent: Int64
    public var stream: String
}

/// What Visor reads of a DeviceState message.
public struct DeviceState: Equatable {
    public var battery: Battery?
    public var `case`: CaseBattery?
    public var camera: String?
    public var hinge: String?
    public var led: Led?
    public var mount: String?
    public var deepSleepPending: Bool?
    public var inDeepSleep: Bool?
    public var thermal: Thermal?
    public var streamingActive: Bool?
    public var storage: Storage?
    public var volume: Volume?
    public var assistantAttention: String?
    // The Display's Neural Band, as the Display reports it: battery (23), how tight it sits (30), which way round (34).
    public var bandBattery: Int32?
    public var bandCharging: Bool?
    public var bandFit: String?
    public var bandOrientation: String?

    public init() {}

    public var worn: Bool? { mount.map { $0 == "DON" } }
}

public func isDeviceStateType(_ messageType: Int) -> Bool { DEVICE_STATE_TYPES.contains(messageType) }

/// A touch of the touchpad or a press of a button: [source] `captouch`, `capture_button` or `action_button`.
public struct GlassesInput: Equatable {
    public let source: String
    public let action: String
}

// The Meta app's CaptouchState, CaptureButtonState and ActionButtonState.
private let CAPTOUCH: [Int64: String] = [
    1: "SINGLE_TAP", 2: "DOUBLE_TAP", 3: "TAP_HOLD", 4: "SWIPE_BACKWARD", 5: "SWIPE_FORWARD",
    6: "SLIDE_BACKWARD", 7: "SLIDE_FORWARD", 8: "TRIPLE_TAP", 9: "PRESENCE_TOUCHED", 10: "PRESENCE_CLEAR",
    11: "PALM_TAP", 12: "PALM_HOLD",
]
private let CAPTURE_BUTTON: [Int64: String] = [
    1: "SHORT_PRESS_DOWN", 2: "LONG_PRESS", 3: "VERY_LONG_PRESS", 4: "VERY_VERY_LONG_PRESS",
    5: "SHORT_PRESS_UP", 6: "EXTREMELY_LONG_PRESS", 7: "VERY_VERY_LONG_PRESS_UP", 8: "DOUBLE_PRESS",
]
private let ACTION_BUTTON: [Int64: String] = [1: "SHORT_PRESS_DOWN", 2: "SHORT_PRESS_UP", 3: "LONG_PRESS_UP"]

/// The touches and presses one svc28 push carries (fields 4, 5 and 29), each an event of its own. The opening
/// snapshot only repeats the last ones, so it has none.
public func decodeInputs(_ messageType: Int, _ payload: [UInt8], display: Bool) throws -> [GlassesInput] {
    if messageType == MT_DEVICE_STATE_START { return [] }
    let top = try Wire.parse(display ? try Wire.parse(payload).bytes(1) : payload)
    return [
        input(top, 5, "captouch", CAPTOUCH),
        input(top, 4, "capture_button", CAPTURE_BUTTON),
        input(top, 29, "action_button", ACTION_BUTTON),
    ].compactMap { $0 }
}

private func input(_ top: Wire.Fields, _ field: Int, _ source: String, _ table: [Int64: String]) -> GlassesInput? {
    guard top.has(field), let action = table[top.varint(field)] else { return nil }
    return GlassesInput(source: source, action: action)
}

/// [base] with what a svc28 DeviceState message, full or partial, carries. The Display sends it wrapped,
/// HNDeviceState {1: stateCommon, 2: deviceLockState}, and Meta's app unwraps it by device type: [display].
public func decodeDeviceStatePush(_ payload: [UInt8], display: Bool, base: DeviceState?) throws -> DeviceState {
    try decodeDeviceStateFull(display ? try Wire.parse(payload).bytes(1) : payload, base ?? DeviceState())
}

private let BAND_FIT: [Int64: String] = [0: "OFF", 1: "LOOSE", 2: "TIGHT", 3: "UNKNOWN"]
private let BAND_ORIENTATION: [Int64: String] = [0: "UNKNOWN", 1: "INCONCLUSIVE", 2: "CORRECT", 3: "INCORRECT"]

private func text(_ fields: Wire.Fields, _ number: Int) -> String { kotlinDecodeToString(fields.bytes(number)) }

/// A varint read back as the signed 32-bit field it was written from.
private func int32(_ value: Int64) -> Int32 { Int32(truncatingIfNeeded: value) }

private func bool(_ value: Int64) -> Bool { value != 0 }

private func decodeCase(_ c: Wire.Fields) -> CaseBattery {
    let level = int32(c.varint(3))
    // The app's default when the field is absent.
    let scale = c.varint(7) != 0 ? c.varint(7) : 4
    let known = Int64(level) >= 0 && Int64(level) <= scale
    let firmware = text(c, 5)
    let serial = text(c, 4)
    return CaseBattery(
        known: known, present: bool(c.varint(8)), level: level, scale: scale,
        percent: known && scale == 100 ? level : nil,
        charging: bool(c.varint(2)), health: name(BATTERY_HEALTH, c.varint(1)),
        serial: serial.isEmpty ? nil : serial,
        firmware: firmware == "" || firmware == "0.0.0" ? nil : firmware,
        platform: name(CASE_PLATFORM, c.varint(9)),
        incompatibleCharger: bool(c.varint(6)), liquidDetected: bool(c.varint(10)))
}

private func decodeDeviceStateFull(_ payload: [UInt8], _ base: DeviceState) throws -> DeviceState {
    let top = try Wire.parse(payload)
    var state = base

    if top.has(1) {
        let b = try Wire.parse(top.bytes(1))
        let charge = name(CHARGE_STATE, b.varint(2))
        state.battery = Battery(
            percent: b.varint(3), charging: CHARGING_STATES.contains(charge), chargeState: charge,
            health: name(BATTERY_HEALTH, b.varint(1)),
            volts: Double(b.varint(5)) / 1000.0, temperatureC: Double(b.varint(4)) / 1000.0)
    }
    if top.has(2) { state.case = decodeCase(try Wire.parse(top.bytes(2))) }
    if top.has(3) { state.camera = name(CAMERA_STATE, top.varint(3)) }
    if top.has(6) { state.hinge = name(HINGE, top.varint(6)) }
    if top.has(8) {
        let led = try Wire.parse(top.bytes(8))
        state.led = Led(ledOk: bool(led.varint(1)), privacyLedOk: bool(led.varint(2)),
                        ledActive: bool(led.varint(3)), privacyLedActive: bool(led.varint(4)))
    }
    if top.has(9) { state.mount = name(MOUNT_STATE, top.varint(9)) }
    if top.has(10) {
        let p = try Wire.parse(top.bytes(10))
        state.deepSleepPending = bool(p.varint(1))
        state.inDeepSleep = bool(p.varint(2))
    }
    if top.has(13) {
        let t = try Wire.parse(top.bytes(13))
        state.thermal = Thermal(health: name(THERMAL_HEALTH, t.varint(1)), temperature: t.varint(2),
                                throttling: bool(t.varint(3)), throttleReason: t.varint(4))
    }
    if top.has(17) { state.streamingActive = bool(top.varint(17)) }
    if top.has(21) {
        let s = try Wire.parse(top.bytes(21))
        state.storage = Storage(freeMb: s.varint(1), totalMb: s.varint(2))
    }
    if top.has(23) {
        // EmgBatteryState {1 level, 2 charge: CHARGING 1, NOT_CHARGING 2}.
        let b = try Wire.parse(top.bytes(23))
        state.bandBattery = int32(b.varint(1))
        state.bandCharging = b.varint(2) == 1
    }
    if top.has(30) { state.bandFit = name(BAND_FIT, try Wire.parse(top.bytes(30)).varint(1)) }
    if top.has(34) { state.bandOrientation = name(BAND_ORIENTATION, try Wire.parse(top.bytes(34)).varint(1)) }
    if top.has(25) {
        let v = try Wire.parse(top.bytes(25))
        state.volume = Volume(level: v.varint(1), percent: v.varint(3), stream: name(VOLUME_STREAM, v.varint(2)))
    }
    if top.has(31) {
        let a = try Wire.parse(top.bytes(31))
        state.assistantAttention = name(ASSISTANT_ATTENTION, a.varint(1))
    }
    return state
}

/// A CompanionDeviceInit (message type 1000) that subscribes to DEVICE_STATE, its request id drawn from [random].
public func subscribePayload(_ random: RandomSource) throws -> [UInt8] {
    try Wire.fieldBytes(1, Wire.encodeVarint(SUBSCRIPTION_DEVICE_STATE)) +
        Wire.fieldString(2, uuidText(LinkUuid.random(using: random)))
}

/// Subscribe on [channel], or on a new one when nil or no longer open for svc28, and return it. Every new channel is a
/// subscription of its own and gets every push again; asking again on the same one only brings a fresh snapshot.
public func subscribeOn(_ connection: DataXConnection, _ channel: Int?, _ random: RandomSource) async throws -> Int {
    let payload = try subscribePayload(random)
    // Only a channel's first frame carries the service tag.
    if let channel, connection.localService(channel) == SVC_STATUS {
        try await connection.send(channel, payload, messageType: MT_INIT)
        return channel
    }
    let on = connection.openChannel(SVC_STATUS)
    try await connection.send(on, payload, messageType: MT_INIT, serviceId: SVC_STATUS)
    return on
}
