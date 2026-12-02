import Foundation

/// LinkManager2 messages carried on the Bluetooth control connection.
public enum MediaWifi {
    public static let service = 10
    public static let link = 7
    public static let createSoftAP = 0x1000, softAPInfo = 0x1001, destroySoftAP = 0x1002
    public static let joinAccessPoint = 0x1010, joinResult = 0x1011, leaveAccessPoint = 0x1012
    public static let glassesPort = 20_203

    public enum Bandwidth: Int64 { case unspecified = 0, mhz20, mhz40, mhz80 }
    public enum Band: Int {
        case auto = 0, ghz2 = 2, ghz5 = 5

        public func contains(_ frequency: Int) -> Bool {
            switch self {
            case .auto: return frequency > 0
            case .ghz2: return (2400...2500).contains(frequency)
            case .ghz5: return (4900...5900).contains(frequency)
            }
        }
    }
    public struct Credentials: Equatable {
        public let ssid: String, passphrase: String
        public init(ssid: String, passphrase: String) {
            self.ssid = ssid
            self.passphrase = passphrase
        }
    }
    public struct JoinResult: Equatable {
        public let status: Int, address: String?, port: Int
        public var ok: Bool { status == 1 && address?.isEmpty == false && port > 0 }
        public var statusName: String { MediaWifi.statusName(status, names: MediaWifi.joinStatuses) }
    }
    public struct SoftAPInfo: Equatable {
        public let status: Int, address: String?, port: Int, credentials: Credentials
        public var ok: Bool { status == 1 && address?.isEmpty == false && !credentials.ssid.isEmpty }
        public var statusName: String { MediaWifi.statusName(status, names: MediaWifi.softAPStatuses) }
    }

    private static let joinStatuses = [
        "UNKNOWN", "SUCCESS", "INTERNAL_ERROR", "JOIN_FAILED", "UNAVAILABLE", "BAD_INPUT", "TIMED_OUT",
        "CANCELLED", "BUSY", "WIFI_NOT_ENABLED", "THROTTLED_THERMAL", "THROTTLED_LOW_BATTERY",
    ]
    private static let softAPStatuses = ["UNKNOWN", "SUCCESS", "INTERNAL_ERROR", "START_AP_FAILED", "GET_IP_FAILED"]

    private static func statusName(_ status: Int, names: [String]) -> String {
        names.indices.contains(status) ? names[status] : "status \(status)"
    }
    private static func bytes(_ id: UUID) -> [UInt8] {
        var value = id.uuid
        return withUnsafeBytes(of: &value, Array.init)
    }
    public static func joinPacket(_ credentials: Credentials, bandwidth: Bandwidth = .unspecified,
                                  id: UUID = UUID()) throws -> [UInt8] {
        try Wire.fieldString(1, credentials.ssid) + Wire.fieldString(2, credentials.passphrase)
            + Wire.fieldBytes(3, bytes(id)) + Wire.fieldVarintNonZero(4, bandwidth.rawValue)
    }
    public static func softAPPacket(_ credentials: Credentials, country: String, id: UUID = UUID()) throws -> [UInt8] {
        let settings = try Wire.fieldString(1, credentials.ssid) + Wire.fieldString(2, credentials.passphrase)
        var packet = try Wire.fieldVarintNonZero(3, 1) + Wire.fieldVarintNonZero(4, 6)
        packet += try Wire.fieldString(6, country) + Wire.fieldBytes(7, bytes(id))
        packet += try Wire.fieldBytes(8, settings) + Wire.fieldVarintNonZero(9, Bandwidth.mhz20.rawValue)
        return packet
    }
    public static func decodeJoin(_ payload: [UInt8]) throws -> JoinResult {
        let fields = try Wire.parse(payload)
        return JoinResult(status: narrow(fields.varint(1)), address: try firstAddress(fields), port: narrow(fields.varint(3)))
    }
    public static func decodeSoftAP(_ payload: [UInt8], fallback: Credentials) throws -> SoftAPInfo {
        let fields = try Wire.parse(payload)
        let address = try firstAddress(fields).map { $0.components(separatedBy: "/")[0] }
        let supplied = try fields.repeatedBytes(3).first.map(Wire.parse)
        let ssid = kotlinDecodeToString(supplied?.bytes(1) ?? [])
        let password = kotlinDecodeToString(supplied?.bytes(2) ?? [])
        let port = narrow(fields.varint(4))
        return SoftAPInfo(status: narrow(fields.varint(1)), address: address, port: port > 0 ? port : glassesPort,
                          credentials: Credentials(ssid: ssid.isEmpty ? fallback.ssid : ssid,
                                                   passphrase: password.isEmpty ? fallback.passphrase : password))
    }
    private static func firstAddress(_ fields: Wire.Fields) throws -> String? {
        try fields.repeatedBytes(2).map { kotlinDecodeToString(try Wire.parse($0).bytes(3)) }.first { !$0.isEmpty }
    }
    private static func narrow(_ value: Int64) -> Int { Int(Int32(truncatingIfNeeded: value)) }

    public static func radioTakesTurns(own: Int, group: Int, dualBandSimultaneous: Bool) -> Bool {
        guard own > 0, own != group else { return false }
        return (own < 3000) == (group < 3000) || !dualBandSimultaneous
    }
    public static func randomPassword() -> String {
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<20).map { _ in alphabet[Int.random(in: alphabet.indices)] })
    }
}
