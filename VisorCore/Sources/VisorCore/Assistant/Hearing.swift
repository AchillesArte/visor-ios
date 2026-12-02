import Foundation

public enum HearingRun: Int64 {
    case unknown, on, paused, off, paused_by_user
    public var isPaused: Bool { self == .paused || self == .paused_by_user }
}
public enum HearingMode: Int64 { case unset, focus, correction, correction_setup, correction_fitting, correction_narrow = 10 }
public enum HearingCause: Int64 {
    case none, phone_call, music, live_streaming, streaming_audio, capturing_video, thermal = 7, shutdown, timeout, crash
}
public enum HearingRefusal: Int64 {
    case unknown, nux_required, free_trial_ended, subscription_expired, geogated, bt_required,
         outside_grace_period, invalid_device, user_settings_failed, no_access, enable_failed
}
public enum FocusStyle: Int64 { case standard = 1, boosted }
public enum HearingEar: Int64 { case left = 1, right }
public struct HearingThresholds {
    public let at1k, at2k, at4k: Int32
    public init(at1k: Int32, at2k: Int32, at4k: Int32) { self.at1k = at1k; self.at2k = at2k; self.at4k = at4k }
}

public struct CorrectionTone: Equatable {
    public var volume, sharpness, balance: Int32
    public var noisy: Bool
    public init(volume: Int32 = 0, sharpness: Int32 = 0, balance: Int32 = 0, noisy: Bool = false) {
        self.volume = volume
        self.sharpness = sharpness
        self.balance = balance
        self.noisy = noisy
    }
}

public enum HearingEffect: Equatable {
    case note(String), toneAnswer(Bool), fitAnswer(Bool)
}

/// Pure state transition for an incoming hearing-service message.
public struct HearingState: Equatable {
    public var run: HearingRun = .unknown
    public var cause: HearingCause = .none
    public var style: FocusStyle?
    public var volume: Int32?
    public var refusal: HearingRefusal?
    public var mode: HearingMode = .unset
    public var fitted: Bool?
    public var correction: CorrectionTone?
    public var at: Int64 = 0
    public init() {}

    @discardableResult public mutating func receive(_ type: Int, _ payload: [UInt8], at time: Int64) throws -> [HearingEffect] {
        guard let f = try? Wire.parse(payload) else { return [] }
        switch type {
        case 1:
            let setting = try f.has(5) ? Wire.parse(f.bytes(5)) : nil
            let tone = try f.has(4) ? Wire.parse(f.bytes(4)) : nil
            let profile = try f.has(8) ? Wire.parse(f.bytes(8)) : nil
            run = HearingRun(rawValue: f.varint(1)) ?? .unknown
            cause = HearingCause(rawValue: f.varint(2)) ?? .none
            if let setting {
                if setting.has(13), let preset = FocusStyle(rawValue: setting.varint(13)) { style = preset }
                if setting.has(2) { volume = Int32(truncatingIfNeeded: setting.varint(2)) }
            }
            if run == .on { refusal = nil }
            if f.has(3) { mode = HearingMode(rawValue: f.varint(3)) ?? .unset }
            if let profile { fitted = profile.varint(1) == 1 }
            if let tone {
                correction = CorrectionTone(volume: Int32(truncatingIfNeeded: tone.varint(1)),
                    sharpness: Int32(truncatingIfNeeded: tone.varint(2)),
                    balance: Int32(truncatingIfNeeded: tone.varint(3)), noisy: tone.varint(4) == 2)
            }
            at = time
            let reason = f.has(2) ? " (\(cause))" : ""
            let fit = fitted.map { $0 ? ", fitted" : ", not fitted" } ?? ""
            return [.note("\(mode): \(run)" + reason + fit)]
        case 7:
            let why = HearingRefusal(rawValue: f.varint(1)) ?? .unknown
            refusal = why
            run = .off
            at = time
            return [.note("Start refused: \(why)")]
        case 18: return [.note("Conversation focus did not take the style or volume")]
        case 17:
            let played = f.varint(3) == 1
            return played ? [.toneAnswer(true)] : [.toneAnswer(false), .note("Tone not played (code \(f.varint(2)))")]
        case 6:
            let ok = f.varint(1) == 1
            return [.fitAnswer(ok), .note(ok ? "Hearing correction profile made" : "Hearing correction profile failed")]
        case 22: return [.note("Hearing correction did not take the sound")]
        case 8: return []
        default: return [.note("message type \(type) not handled")]
        }
    }
}

/// Command bytes and transport addressing are kept separate for offline replay.
public struct HearingRequest: Equatable {
    public let service, type: Int
    public let payload: [UInt8]
    public static func start(mode: HearingMode, style: FocusStyle?, uuid: String) throws -> Self {
        var data = try [SnApp.data("requestedMode", Int32(mode.rawValue)), SnApp.data("hearingTrigger", Int32(9)), SnApp.data("hearingSessionId", uuid)]
        if let style { data.append(try SnApp.data("enhancementPreset", Int32(style.rawValue))) }
        return try Self(service: 28, type: SnApp.MT_START_APP, payload: SnApp.app(22, data))
    }
    public static func stop() throws -> Self {
        try Self(service: 28, type: SnApp.MT_STOP_APP, payload: SnApp.app(22))
    }
    public static func resume(uuid: String) throws -> Self {
        try Self(service: 31337, type: 20, payload: Wire.fieldString(1, uuid))
    }
    public static func tone(_ ear: HearingEar, hz: Int32, dbHl: Int32, on: Bool, id: Int32) throws -> Self {
        let p = try Wire.fieldVarint(1, ear.rawValue) + Wire.fieldVarint(2, Int64(hz)) + Wire.fieldVarint(3, level(dbHl)) +
                Wire.fieldVarint(4, on ? 1 : 0) + Wire.fieldVarint(5, Int64(id))
        return Self(service: 31337, type: 2, payload: p)
    }
    private static func level(_ db: Int32) -> Int64 { Int64(min(70, max(10, db))) }
    public static func fit(left: HearingThresholds, right: HearingThresholds, uuid: String) throws -> Self {
        func side(_ t: HearingThresholds) throws -> [UInt8] {
            try Wire.fieldVarint(1, level(t.at1k)) + Wire.fieldVarint(2, level(t.at2k)) + Wire.fieldVarint(3, level(t.at4k))
        }
        return try Self(service: 31337, type: 5, payload: Wire.fieldBytes(1, side(left)) + Wire.fieldBytes(2, side(right)) + Wire.fieldString(3, uuid))
    }
    public static func correction(_ tone: CorrectionTone) throws -> Self {
        func adjust(_ v: Int32) -> Int64 { Int64(min(3, max(-3, v))) }
        let p = try Wire.fieldVarintUnsigned(1, adjust(tone.volume)) + Wire.fieldVarintUnsigned(2, adjust(tone.sharpness)) +
                Wire.fieldVarintUnsigned(3, adjust(tone.balance)) + Wire.fieldVarint(4, tone.noisy ? 2 : 1)
        return Self(service: 31337, type: 4, payload: p)
    }
    public static func tune(style: FocusStyle, volume: Int32, uuid: String) throws -> Self {
        let p = try Wire.fieldVarintUnsigned(2, Int64(min(2,max(-2,volume)))) + Wire.fieldString(10, "1") +
                Wire.fieldString(11, uuid) + Wire.fieldVarint(13, style.rawValue)
        return Self(service: 31337, type: 15, payload: p)
    }
}
