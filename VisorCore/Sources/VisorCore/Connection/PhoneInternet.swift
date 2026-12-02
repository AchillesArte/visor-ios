import Foundation

/// What the glasses must hear from "the phone" before they run cloud features such as Live AI.
/// Port of app/.../connection/InternetSwitch.kt (Android Visor).
///
/// svc41108 internet_switch: the Display asks on a channel of its own (type 6 LISTEN). The phone answers on the
/// mirror channel and also writes the state on its own channel of the service (type 3 COMPANION_STATE):
/// {1 connected} {2 metered} {3 {1 dns}...}. The Display keeps its apps off the phone's internet, and says
/// "not connected to phone", until it hears the phone is connected.
/// svc76 wearables_ping: a ping (type 1) is answered with PingResult {1 hasInternet} (type 2).
public struct PhoneInternetState: Equatable {
    public var connected: Bool
    public var metered: Bool
    public var dns: [String]
    public init(connected: Bool, metered: Bool = false, dns: [String] = []) {
        self.connected = connected; self.metered = metered; self.dns = dns
    }

    public func encoded() throws -> [UInt8] {
        var dnsBytes: [UInt8] = []
        for a in dns { dnsBytes += try Wire.fieldString(1, a) }
        return try Wire.fieldVarint(1, connected ? 1 : 0) + Wire.fieldVarint(2, metered ? 1 : 0) + Wire.fieldBytes(3, dnsBytes)
    }
}

public let SVC_INTERNET_SWITCH = 41108
public let SVC_WEARABLES_PING = 76

public final class InternetSwitchResponder: Responder {
    public static let MT_COMPANION_STATE = 3
    public static let MT_LISTEN = 6
    private let state: () -> PhoneInternetState
    private let note: (String) -> Void

    public init(state: @escaping () -> PhoneInternetState, note: @escaping (String) -> Void = { _ in }) {
        self.state = state; self.note = note
    }

    public func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        guard message.info.messageType == Self.MT_LISTEN else { return }
        let s = state()
        note("internet: the glasses asked; the phone is \(s.connected ? "online" : "offline")\(s.metered ? ", metered" : "")")
        let bytes = try s.encoded()
        try await connection.send(DataXConnection.mirror(message.info.channelId), bytes, messageType: Self.MT_COMPANION_STATE)
        try await connection.sendOnService(SVC_INTERNET_SWITCH, Self.MT_COMPANION_STATE, bytes)
    }
}

public final class WearablesPingResponder: Responder {
    public static let MT_PING = 1
    public static let MT_PING_RESULT = 2
    private let online: () -> Bool
    private let note: (String) -> Void

    public init(online: @escaping () -> Bool, note: @escaping (String) -> Void = { _ in }) {
        self.online = online; self.note = note
    }

    public func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        guard message.info.messageType == Self.MT_PING, !message.info.flags.isClosed else { return }
        let on = online()
        note("ping: the glasses asked for internet; answered \(on)")
        try await connection.send(DataXConnection.mirror(message.info.channelId), try Wire.fieldVarint(1, on ? 1 : 0),
                                  messageType: Self.MT_PING_RESULT)
    }
}
