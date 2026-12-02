import Foundation

// Ported from core/connection/DeviceInfo.kt, Canary.kt, Clock.kt and SnApp.kt.

/// svc100 (peer_build_info) device identity: build fingerprint and serial.
public struct DeviceInfo: Equatable {
    public var build: String
    public var serial: String
    public var deviceUuid: String = ""
    public var model: String = ""
    /// The wearables release version (field 9), e.g. 129.0.0.218.272: the store asks by it.
    public var wearablesRelease: String = ""
    /// The classic (BR/EDR) address (field 6), as AA:BB:CC:DD:EE:FF.
    public var btcAddress: String = ""
}

/// A build fingerprint's parts, "Meta/<product>/<device>:14/<id>/<firmware>:<type>/release-keys"; [device] lowercase.
public struct Fingerprint: Equatable {
    public let product: String
    public let device: String
    public let firmware: String
    public let type: String
    /// The device type Meta's update and pack servers know the glasses by.
    public var otaType: String { "ota.\(product).\(type)" }
}

private func substringBefore(_ s: String, _ c: Character) -> String {
    s.firstIndex(of: c).map { String(s[..<$0]) } ?? s
}

private func substringAfter(_ s: String, _ c: Character, _ missing: String) -> String {
    s.firstIndex(of: c).map { String(s[s.index(after: $0)...]) } ?? missing
}

/// Nil without a fingerprint or for one too short to name the device; a missing firmware part reads empty.
public func parseBuild(_ build: String?) -> Fingerprint? {
    guard let build else { return nil }
    let parts = build.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count > 2 else { return nil }
    let release = parts.count > 4 ? parts[4] : nil
    return Fingerprint(
        product: parts[1],
        device: substringBefore(parts[2], ":").lowercased(),
        firmware: release.map { substringBefore($0, ":") } ?? "",
        type: release.map { substringAfter($0, ":", "user") } ?? "")
}

/// The Meta app's product ids by the device codename a build fingerprint names.
private let PRODUCT_IDS: [String: Int] = [
    "stella": 257, "hammerhead": 258, "greatwhite": 259, "zebra": 262, "lager": 263, "mako": 264,
    "pylades": 265, "greathammerhead": 266, "topaz": 267, "orca": 268, "oatmeal": 269, "diamond": 514,
    "colada": 770, "tiki": 771, "swiftlet": 1537, "ithaca": 1538, "amethyst": 1793, "solvang": 2049,
]

public func productId(_ build: String?) -> Int? { parseBuild(build).flatMap { PRODUCT_IDS[$0.device] } }

// Meta Ray-Ban Display.
private let DISPLAY_PRODUCTS: Set<Int> = [259, 270, 271]

public func isDisplayProduct(_ product: Int?) -> Bool { product.map { DISPLAY_PRODUCTS.contains($0) } ?? false }

/// The name Meta sells a model under, for the product ids Visor has seen named; nil for the others.
public func productName(_ product: Int?) -> String? {
    if product == 257 { return "Ray-Ban Stories" }
    if isDisplayProduct(product) { return "Meta Ray-Ban Display" }
    switch product {
    case 264: return "Oakley Meta Vanguard"
    case 265: return "Oakley Meta HSTN"
    case 266: return "Ray-Ban Meta (Gen 2)"
    default: return nil
    }
}

// Audio-only glasses: orca refuses the captures service and Wi-Fi (#80).
private let NO_CAMERA_PRODUCTS: Set<Int> = [268]

/// False for glasses with no camera; true when the product is not known.
public func hasCamera(_ product: Int?) -> Bool { !(product.map { NO_CAMERA_PRODUCTS.contains($0) } ?? false) }

/// Whether a build fingerprint is a Meta Ray-Ban Display's.
public func isDisplayBuild(_ build: String?) -> Bool { isDisplayProduct(productId(build)) }

private func uuidShaped(_ text: String) -> Bool {
    text.utf16.count == 36 && text.split(separator: "-", omittingEmptySubsequences: false).map { $0.utf16.count } == [8, 4, 4, 4, 12]
}

/// Bytes read as ISO-8859-1: each byte one character.
func latin1(_ bytes: [UInt8]) -> String { String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) })) }

/// Decode a svc100/3 DeviceInfo push.
public func decodePeerDeviceInfo(_ payload: [UInt8]) throws -> DeviceInfo {
    let fields = try Wire.parse(payload)
    let deviceUuid = latin1(fields.bytes(4))
    return DeviceInfo(
        build: latin1(fields.bytes(1)),
        serial: latin1(fields.bytes(2)),
        deviceUuid: uuidShaped(deviceUuid) ? deviceUuid : "",
        model: latin1(fields.bytes(8)),
        wearablesRelease: latin1(fields.bytes(9)),
        btcAddress: latin1(fields.bytes(6)))
}

// MARK: - Canary (svc100)

/// The service the canary asks.
public let SVC_PEER_BUILD_INFO = 100
/// GET_INFO, an empty ask: the phone asks the glasses, and the Display's apps ask the phone.
public let MT_PEER_GET_INFO = 1
/// APP_INFO, the phone's answer to a GET_INFO.
public let MT_PEER_APP_INFO = 2
/// RX: the glasses answer with their build info. This arriving is the canary answering.
public let MT_PEER_DEVICE_INFO = 3

private let PLATFORM_ANDROID: Int64 = 2

/// The canary: ask svc100 for the glasses' build info.
public func askPeerDeviceInfo(_ connection: DataXConnection) async throws {
    let channel = connection.openChannel(SVC_PEER_BUILD_INFO)
    try await connection.send(channel, [], messageType: MT_PEER_GET_INFO, serviceId: SVC_PEER_BUILD_INFO)
}

/// AppInfo {1 platform Android, 2 appVersion, 3 osVersion, 4 manufacturer, 5 phoneId, 6 model}; empty strings left out.
public func encodePeerAppInfo(_ appVersion: String, _ osVersion: String, _ manufacturer: String, _ phoneId: String, _ model: String) throws -> [UInt8] {
    var out = try Wire.fieldVarint(1, PLATFORM_ANDROID)
    for (i, s) in [appVersion, osVersion, manufacturer, phoneId, model].enumerated() where !s.isEmpty {
        out += try Wire.fieldString(i + 2, s)
    }
    return out
}

// MARK: - Clock (svc22)

/// The glasses' device info service, where the phone sets their clock.
public let SVC_DEVICE_INFO = 22
/// TX: DeviceInfoRequest {1: Timestamp {1: seconds, 2: nanos}, 2: time zone id, 3: request uuid}.
public let MT_DEVICE_INFO_REQUEST = 1

private func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { let q = a / b; return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q }
private func floorMod(_ a: Int64, _ b: Int64) -> Int64 { a - floorDiv(a, b) * b }

/// The DeviceInfoRequest that sets the clock to [nowMillis] in [zone], with request id [requestId] (16 bytes).
public func clockPayload(nowMillis: Int64, zone: String, requestId: [UInt8]) throws -> [UInt8] {
    let timestamp = try Wire.fieldVarint(1, floorDiv(nowMillis, 1000)) + Wire.fieldVarint(2, floorMod(nowMillis, 1000) * 1_000_000)
    return try Wire.fieldBytes(1, timestamp) + Wire.fieldString(2, zone) + Wire.fieldBytes(3, requestId)
}

/// Set the glasses' clock and time zone to this machine's, as the Meta app does on every connect. Nothing else sets
/// it, and every capture is stamped with it: a pair whose clock fell back after a reboot files new photos weeks ago.
public func syncClock(_ connection: DataXConnection, _ random: RandomSource,
                      nowMillis: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)),
                      zone: String = TimeZone.current.identifier) async throws {
    let requestId = LinkUuid.random(using: random)
    let payload = try clockPayload(nowMillis: nowMillis, zone: zone, requestId: requestId)
    try await connection.send(connection.openChannel(SVC_DEVICE_INFO), payload, messageType: MT_DEVICE_INFO_REQUEST, serviceId: SVC_DEVICE_INFO)
}

// MARK: - SnApp

/// The app manager's StartApp, StopApp and SNIntent, on svc28 (SVC_STATUS) and svc29, and its result codes.
public enum SnApp {
    public static let MT_START_APP = 2000
    public static let MT_START_APP_RESPONSE = 2001
    public static let MT_STOP_APP = 2002
    public static let MT_STOP_APP_RESPONSE = 2003
    public static let MT_SNINTENT = 2300

    public static let SUCCESS: Int64 = 1
    public static let NOT_ENOUGH_BATTERY: Int64 = 6
    public static let THERMAL_THROTTLING: Int64 = 7
    public static let ALREADY_STARTED: Int64 = 12
    public static let DENIED_BY_PEAK_POWER: Int64 = 15

    private static let WORDS = [
        "unknown", "success", "unknown message", "unhandled message", "payload corrupted", "unsupported app",
        "not enough battery", "thermal throttling", "not enough storage", "start failed", "stop failed",
        "not running", "already started", "not enough priority", "charger not connected", "denied by peak power", "power down",
    ]

    /// A start answered [code]: the app runs.
    public static func started(_ code: Int64?) -> Bool { code == SUCCESS || code == ALREADY_STARTED }

    public static func words(_ code: Int64) -> String { code >= 0 && code < Int64(WORDS.count) ? WORDS[Int(code)] : "error \(code)" }

    /// One SNIntentData: the key in field 1, the value in its type's field (2 bool, 3 int, 4 double, 5 bytes).
    public static func data(_ key: String, _ value: Bool) throws -> [UInt8] { try keyField(key) + Wire.fieldVarint(2, value ? 1 : 0) }
    /// Kotlin's Int: a negative value is refused, as Wire.fieldVarint refuses it.
    public static func data(_ key: String, _ value: Int32) throws -> [UInt8] { try keyField(key) + Wire.fieldVarint(3, Int64(value)) }
    public static func data(_ key: String, _ value: Double) throws -> [UInt8] { try keyField(key) + Wire.fieldDouble(4, value) }
    public static func data(_ key: String, _ value: String) throws -> [UInt8] { try keyField(key) + Wire.fieldString(5, value) }

    /// StartApp or StopApp: {1 app, 2 policy, 3 each data}.
    public static func app(_ id: Int64, _ data: [[UInt8]] = [], policy: [UInt8]? = nil) throws -> [UInt8] {
        var out = try Wire.fieldVarint(1, id) + (policy.map { try Wire.fieldBytes(2, $0) } ?? [])
        for d in data { out += try Wire.fieldBytes(3, d) }
        return out
    }

    /// SNIntent: {1 action, 2 each data}.
    public static func intent(_ action: String, _ data: [[UInt8]] = []) throws -> [UInt8] {
        var out = try Wire.fieldString(1, action)
        for d in data { out += try Wire.fieldBytes(2, d) }
        return out
    }

    private static func keyField(_ key: String) throws -> [UInt8] { try Wire.fieldString(1, key) }
}
