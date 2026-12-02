/// The Neural Band's RPC on svc52822. Ported from core/protocol/Band.kt.
///
/// Kotlin `Int` values read off the wire (`varint(n).toInt()`) keep only the low 32 bits, as here.
@inline(__always) private func int32(_ v: Int64) -> Int { Int(Int32(truncatingIfNeeded: v)) }
@inline(__always) private func long(_ v: Int) -> Int64 { Int64(Int32(truncatingIfNeeded: v)) }
@inline(__always) private func flag(_ b: Bool) -> Int64 { b ? 1 : 0 }

public enum Band {
    public static let REQUEST_TYPE = 0x0314
    public static let RESPONSE = 21
    public static let STREAM_UPDATE = 22
    /// The answer's code when the band did what it was asked.
    public static let OK = 0
    /// The PSM the band's GATT names; the glasses' is 128.
    public static let PSM = 129

    public struct Battery: Equatable {
        public let percent: Int
        public let charging: Bool
    }

    /// RpcResponse {1 seq, 2 code, 3 BatteryInfoResp, 4 DeviceInfoResp, 6 ConfigResp, 18 HapticsResp}.
    public struct Response: Equatable {
        public let seq: Int
        public let code: Int
        public let battery: Battery?
        public let leftHanded: Bool?
        public let `protocol`: Int?
        public let haptics: Int?
    }

    /// A gesture, `EmgImu$GestureEvent`: {1 seq, 3 finger, 4 action, 5 derived action}.
    public struct Gesture: Equatable {
        public let type: Int
        public let seq: Int
        public let finger: Int
        public let action: Int
        public let derived: Int
    }

    /// RpcRequest {1 seq, 2 BatteryInfoReq {}}.
    public static func batteryRequest(seq: Int) throws -> [UInt8] { try request(seq, 2, []) }

    /// RpcRequest {1 seq, 3 DeviceInfoReq {}}: the answer names the band's protocol version (field 15).
    public static func deviceInfoRequest(seq: Int) throws -> [UInt8] { try request(seq, 3, []) }

    /// RpcRequest {1 seq, 4 StreamControlReq}: gestures on or off. From protocol 2 a map by stream type (36) with
    /// priority 90 (35) and use case "GenericC50" (37); before it the one bool enableGestures (3).
    public static func gestureStreams(seq: Int, on: Bool, protocol p: Int?) throws -> [UInt8] {
        let sendMap = p == nil || p! >= 2
        let sendBool = p == nil || p! < 2
        let bool = sendBool ? try Wire.fieldVarint(3, flag(on)) : []
        var entries: [UInt8] = []
        if sendMap {
            for type in GESTURE_STREAMS { entries += try entry(type, on) }
            entries += try Wire.fieldVarint(35, PRIORITY_GENERIC_C50) + Wire.fieldString(37, "GenericC50")
        }
        return try request(seq, 4, bool + entries)
    }

    /// Gestures and wrist motion in one StreamControlReq. `motion` nil leaves the IMU out, as `gestureStreams`.
    public static func streams(seq: Int, gestures: Bool, motion: Bool?, protocol p: Int?) throws -> [UInt8] {
        guard let motion else { return try gestureStreams(seq: seq, on: gestures, protocol: p) }
        let sendMap = p == nil || p! >= 2
        let sendBool = p == nil || p! < 2
        var bools: [UInt8] = []
        if sendBool {
            bools = try Wire.fieldVarint(3, flag(gestures))
            for field in MOTION_BOOLS { bools += try Wire.fieldVarint(field, flag(motion)) }
        }
        var entries: [UInt8] = []
        if sendMap {
            for type in GESTURE_STREAMS { entries += try entry(type, gestures) }
            for type in MOTION_STREAMS { entries += try entry(type, motion) }
            entries += try Wire.fieldVarint(35, PRIORITY_GENERIC_C50) + Wire.fieldString(37, "GenericC50")
        }
        return try request(seq, 4, bools + entries)
    }

    private static func entry(_ type: Int, _ on: Bool) throws -> [UInt8] {
        try Wire.fieldBytes(36, Wire.fieldVarint(1, Int64(type)) + Wire.fieldVarint(2, flag(on)))
    }

    /// One reading of the band's IMU: `values` x, y, z, and w for the orientation, in SI units.
    public struct Motion: Equatable {
        public let type: Int
        public let seq: Int
        public let timestamp: Int64
        public let values: [Float]
    }

    public static func isMotion(_ type: Int) -> Bool { MOTION_STREAMS.contains(type) }

    /// EmgImu$RawImu{Gyro,Accel,Mag,Quat}Sample {1 seq, 2 timestamp, 3 channels}: three little-endian int16 scaled,
    /// or four little-endian floats for the orientation. Short channels throw (Kotlin: BufferUnderflowException).
    public static func motion(type: Int, payload: [UInt8]) throws -> Motion {
        let f = try Wire.parse(payload)
        let channels = f.bytes(3)
        func le(_ at: Int, _ size: Int) throws -> UInt32 {
            guard at + size <= channels.count else {
                throw ProtocolError.format("underflow: \(channels.count) channel bytes")
            }
            var v: UInt32 = 0
            for i in 0..<size { v |= UInt32(channels[at + i]) << (8 * UInt32(i)) }
            return v
        }
        var values: [Float] = []
        if type == IMU_QUAT {
            for i in 0..<4 { values.append(Float(bitPattern: try le(4 * i, 4))) }
        } else {
            let scale: Float = type == IMU_GYRO ? GYRO_RAD_S : type == IMU_ACCEL ? ACCEL_M_S2 : 1
            for i in 0..<3 { values.append(Float(Int16(truncatingIfNeeded: try le(2 * i, 2))) * scale) }
        }
        return Motion(type: type, seq: int32(f.varint(1)), timestamp: f.varint(2), values: values)
    }

    public static let IMU_GYRO = 15
    public static let IMU_ACCEL = 16
    public static let IMU_MAG = 17
    public static let IMU_QUAT = 18

    /// RpcRequest {1 seq, 11 GestureAckReq {1 gesture seq, 2 source MWA_ANDROID, 3 topology DIRECT}}.
    public static func gestureAck(seq: Int, gesture: Int) throws -> [UInt8] {
        try request(seq, 11, Wire.fieldVarint(1, long(gesture)) + Wire.fieldVarint(2, SOURCE_MWA_ANDROID)
            + Wire.fieldVarint(3, TOPOLOGY_DIRECT))
    }

    /// RpcRequest {1 seq, 17 HapticsReq {1 VibrateReq {1 duration ms, 3 amplitude 0-255}}}.
    public static func vibrate(seq: Int, millis: Int64, amplitude: Int) throws -> [UInt8] {
        try request(seq, 17, Wire.fieldBytes(1, Wire.fieldVarint(1, millis) + Wire.fieldVarint(3, long(amplitude))))
    }

    public static let OTA_ITEM_FIRMWARE = 0
    public static let OTA_ITEM_LATEST_FIRMWARE = 1
    public static let OTA_ITEM_ML_MODEL = 2

    public struct OtaInfo: Equatable {
        public let firmware: Int64
        public let latest: Int64
        public let ml: Int64
        public let kek: Int64
        public let device: Int
        public let state: Int
        public let unavailable: Int
    }

    /// RpcRequest {1 seq, 7 OtaReq {1 DeviceInfoRequest {}}}.
    public static func otaDeviceInfo(seq: Int) throws -> [UInt8] { try request(seq, 7, Wire.fieldBytes(1, [])) }

    /// The seq an answer echoes.
    public static func seqOf(_ payload: [UInt8]) throws -> Int { int32(try Wire.parse(payload).varint(1)) }

    /// The OTA device info in an answer (OtaResp 2), or nil for another answer.
    public static func otaInfo(_ payload: [UInt8]) throws -> OtaInfo? {
        let top = try Wire.parse(payload)
        guard top.has(8) else { return nil }
        let ota = try Wire.parse(top.bytes(8))
        guard ota.has(2) else { return nil }
        let info = try Wire.parse(ota.bytes(2))
        // Kotlin `associate`: a later item of the same key wins.
        var items: [Int: Int64] = [:]
        for raw in info.repeatedBytes(5) {
            let it = try Wire.parse(raw)
            items[int32(it.varint(1))] = it.varint(2)
        }
        return OtaInfo(
            firmware: items[OTA_ITEM_FIRMWARE] ?? 0, latest: items[OTA_ITEM_LATEST_FIRMWARE] ?? 0,
            ml: items[OTA_ITEM_ML_MODEL] ?? 0, kek: info.varint(6), device: int32(info.varint(3)),
            state: int32(info.varint(4)), unavailable: int32(info.varint(7)))
    }

    public static func isGesture(_ type: Int) -> Bool { type == 13 || (60...200).contains(type) }

    public static func gesture(type: Int, payload: [UInt8]) throws -> Gesture {
        let f = try Wire.parse(payload)
        return Gesture(type: type, seq: int32(f.varint(1)), finger: int32(f.varint(3)), action: int32(f.varint(4)),
                       derived: int32(f.varint(5)))
    }

    /// RpcRequest {1 seq, 5 ConfigReq}: with `leftHanded` it sets the wrist (field 10), nil reads the config.
    public static func configRequest(seq: Int, leftHanded: Bool? = nil) throws -> [UInt8] {
        try request(seq, 5, leftHanded.map { try Wire.fieldVarint(10, flag($0)) } ?? [])
    }

    public static func response(_ payload: [UInt8]) throws -> Response {
        let f = try Wire.parse(payload)
        let battery = f.has(3) ? try battery(Wire.parse(f.bytes(3)).bytes(1)) : nil
        var left: Bool? = nil
        if f.has(6) { let c = try Wire.parse(f.bytes(6)); left = c.has(10) ? c.varint(10) != 0 : nil }
        var proto: Int? = nil
        if f.has(4) { let d = try Wire.parse(f.bytes(4)); proto = d.has(15) ? int32(d.varint(15)) : nil }
        var haptics: Int? = nil
        if f.has(18) { let h = try Wire.parse(f.bytes(18)); haptics = h.has(1) ? int32(h.varint(1)) : nil }
        return Response(seq: int32(f.varint(1)), code: int32(f.varint(2)), battery: battery, leftHanded: left,
                        protocol: proto, haptics: haptics)
    }

    /// RpcStreamUpdate field 2, BatteryUpdate {1 BatteryData}.
    public static func streamBattery(_ payload: [UInt8]) throws -> Battery? {
        let f = try Wire.parse(payload)
        return f.has(2) ? try battery(Wire.parse(f.bytes(2)).bytes(1)) : nil
    }

    // BatteryData {1 level, 2 charging, 3 temperature, 4 mV, 5 mA, 6 RTC seconds}.
    private static func battery(_ data: [UInt8]) throws -> Battery? {
        let d = try Wire.parse(data)
        return d.has(1) ? Battery(percent: int32(d.varint(1)), charging: d.varint(2) != 0) : nil
    }

    private static func request(_ seq: Int, _ field: Int, _ body: [UInt8]) throws -> [UInt8] {
        try Wire.fieldVarint(1, long(seq)) + Wire.fieldBytes(field, body)
    }

    // Every gesture stream the Meta app turns on: 60-70, 100-109, 150-156 and 200.
    private static let GESTURE_STREAMS: [Int] = Array(60...70) + Array(100...109) + Array(150...156) + [200]
    private static let MOTION_STREAMS = [IMU_GYRO, IMU_ACCEL, IMU_MAG, IMU_QUAT]
    private static let MOTION_BOOLS = [5, 6, 7, 8]
    private static let GYRO_RAD_S: Float = 0.0012217305
    private static let ACCEL_M_S2: Float = 0.0023928226
    private static let PRIORITY_GENERIC_C50: Int64 = 90
    private static let SOURCE_MWA_ANDROID: Int64 = 2
    private static let TOPOLOGY_DIRECT: Int64 = 0
}

/// svc150's NotifyLease {1 peerKeyHint, 2 leaseType}: the Display taking its band.
public struct NotifyLease: Equatable {
    public let keyHint: [UInt8]
    public let type: Int
    /// A relay lease leaves the band's own phone link up; the others ask the phone to step back.
    public var relay: Bool { type == NotifyLease.RELAY }

    public static let MESSAGE_TYPE = 1
    public static let RELAY = 1
    public static let OK = 0x0000
    public static let UNKNOWN_TYPE = 0xD001
    public static let BAD_REQUEST = 0xD010

    public static func decode(_ payload: [UInt8]) throws -> NotifyLease {
        let f = try Wire.parse(payload)
        return NotifyLease(keyHint: f.bytes(1), type: int32(f.varint(2)))
    }
}
