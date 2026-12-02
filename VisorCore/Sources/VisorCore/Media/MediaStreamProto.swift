/// Messages exchanged with the media streaming service.
public enum MediaStreamProto {
    public enum MessageType: Int {
        case codecConfigurationUpdateRequest = 1, codecConfigurationUpdateResponse
        case configureAudioStreamRequest, configureAudioStreamResponse
        case configureVideoStreamRequest, configureVideoStreamResponse
        case controlStreamRequest, controlStreamResponse, audioCastBuffer, videoCastBuffer
        case audioCastBufferEnd, videoCastBufferEnd, controlStreamStopped
        case streamingLifecycleNotification = 19, systemHealthEvent = 21
        case supportedConfigurationUpdateRequest, userEventNotification, streamTelemetryEvent = 25
        case sessionSettings = 27, updateClientAppSettings
        case photoCastBuffer = 34, photoCastBufferEnd, metadataCastBuffer, configureMediaStreamFeatures = 40
    }
    public enum Action: Int { case start = 1, stop }
    public enum CodecType: Int { case audio = 1, video }
    public static let stopBatteryLow: Int64 = 4, stopThermal: Int64 = 5, stopTemplesClosed: Int64 = 9

    public static func sessionSettings(app: Int32, doffTimerSec: Int32, inactivityTimerSec: Int32,
                                       bypassDonCheck: Bool, allowOcr: Bool = false) throws -> [UInt8] {
        let timers = try Wire.fieldVarint(1, Int64(doffTimerSec)) + Wire.fieldVarint(2, Int64(inactivityTimerSec))
        let overrides = try Wire.fieldVarint(1, bypassDonCheck ? 1 : 0) + Wire.fieldVarint(2, 0)
            + Wire.fieldVarint(3, 1) + Wire.fieldVarint(4, allowOcr ? 1 : 0)
        return try Wire.fieldBytes(3, timers) + Wire.fieldVarint(4, Int64(app)) + Wire.fieldBytes(5, overrides)
    }

    public static func configureAudio(nonce: Int32, sampleRate: Int32 = 48_000, bitrate: Int32 = 96_000,
                                      channels: Int32 = 2, enabled: Bool = true) throws -> [UInt8] {
        let config = try Wire.fieldString(1, "audio/mp4a-latm") + Wire.fieldVarint(2, Int64(sampleRate))
            + Wire.fieldVarint(3, Int64(bitrate)) + Wire.fieldVarint(4, Int64(channels)) + Wire.fieldVarint(5, 0)
        return try configuration(nonce, config, enabled)
    }

    public static func configureVideo(nonce: Int32, mime: String = "video/hevc", width: Int32, height: Int32,
                                      bitrate: Int32, frameRate: Int32, iFrameInterval: Int32, eisMode: Int32 = 1,
                                      captureFrameRate: Int32? = nil) throws -> [UInt8] {
        var config = try Wire.fieldString(1, mime)
        let values = [width, height, bitrate, frameRate, iFrameInterval, eisMode, captureFrameRate ?? frameRate]
        for (offset, value) in values.enumerated() { config += try Wire.fieldVarint(offset + 2, Int64(value)) }
        return try configuration(nonce, config, true)
    }

    private static func configuration(_ nonce: Int32, _ config: [UInt8], _ enabled: Bool) throws -> [UInt8] {
        try Wire.fieldVarint(1, Int64(nonce)) + Wire.fieldBytes(2, config) + Wire.fieldVarint(3, enabled ? 1 : 0)
    }
    public static func requestPhotoCapture() -> [UInt8] { [0x10, 4] }
    public static func controlStream(nonce: Int32, action: Int32) throws -> [UInt8] {
        try Wire.fieldVarint(1, Int64(nonce)) + Wire.fieldVarint(2, Int64(action))
    }
    public static func parseAnswer(_ bytes: [UInt8]) throws -> (nonce: Int64, code: Int64, reason: String) {
        let fields = try Wire.parse(bytes)
        let error = try Wire.parse(fields.bytes(2))
        return (fields.varint(1), error.varint(1), String(decoding: error.bytes(2), as: UTF8.self))
    }
    public static func parseStopped(_ bytes: [UInt8]) throws -> Int64 { try Wire.parse(bytes).varint(2) }
    public static func parseHealth(_ bytes: [UInt8]) throws -> (status: Int64, type: Int64, level: Int64) {
        let fields = try Wire.parse(bytes)
        let raw = fields.varint(3)
        return (fields.varint(1), fields.varint(2), Int64(UInt64(bitPattern: raw) >> 1) ^ -(raw & 1))
    }
    public static func thermalWords(_ status: Int64) -> String? {
        switch status {
        case 1: return "CRITICAL"
        case 2: return "SEVERE"
        case 3: return "MODERATE"
        case 4, 5: return "NORMAL"
        default: return nil
        }
    }
    public static func errorWords(_ code: Int64) -> String {
        let words = ["success", "internal error", "invalid parameter", "unsupported parameter", "glasses not worn", "busy"]
        return code >= 0 && code < words.count ? words[Int(code)] : "error \(code)"
    }
    public static func stopReasonWords(_ reason: Int64) -> String {
        let words = ["unknown", "user initiated", "system preempt", "system shutdown", "battery low",
                     "thermal threshold", "inactivity", "camera failure", "doff", "temples closed", "audio failure",
                     "mobile stream error", "peak power interrupt", "user pause", "tamper detected", "hardware toggle",
                     "shutdown for battery", "frame initiated", "client preempt", "version not supported", "client initiated",
                     "companion requested stop", "weak signal", "service destroyed"]
        let index = Int(Int32(truncatingIfNeeded: reason))
        return words.indices.contains(index) ? words[index] : "reason \(reason)"
    }
}
