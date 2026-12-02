import Foundation
#if canImport(ExternalAccessory) && os(iOS)
import ExternalAccessory
#endif

/// The iAP2 protocol string the glasses speak to companion apps. Meta's own Device Access Toolkit sample declares it
/// (UISupportedExternalAccessoryProtocols) and is signed with a free Apple ID and EMPTY entitlements, so a sideloaded
/// app may open it. Whether it carries the same AirShield bytes as RFCOMM is the open question the first run answers.
public let META_EA_PROTOCOL = "com.meta.ar.wearable"

/// One accessory iOS reports as connected, for the diagnostics screen and the capture log.
public struct AccessoryDescription: Equatable, Sendable {
    public let name: String
    public let manufacturer: String
    public let model: String
    public let serial: String
    public let firmware: String
    public let hardware: String
    public let connectionId: Int
    public let protocols: [String]
    public init(name: String, manufacturer: String, model: String, serial: String, firmware: String, hardware: String,
                connectionId: Int, protocols: [String]) {
        self.name = name; self.manufacturer = manufacturer; self.model = model; self.serial = serial
        self.firmware = firmware; self.hardware = hardware; self.connectionId = connectionId; self.protocols = protocols
    }
    public var summary: String {
        "\(name) [\(manufacturer) \(model)] fw \(firmware) hw \(hardware) id \(connectionId): " + protocols.joined(separator: ", ")
    }
}

#if canImport(ExternalAccessory) && os(iOS)
/// The glasses over iAP2 (ExternalAccessory): EAAccessoryManager finds them, EASession(accessory, forProtocol:) opens
/// the streams, and SduStream frames AirShield over them as it does over RFCOMM.
public enum ExternalAccessoryLink {
    /// Start iOS's connect/disconnect notifications; call once, early.
    @MainActor public static func watch() { EAAccessoryManager.shared().registerForLocalNotifications() }

    /// Every connected accessory iOS shows this app (only those with a protocol the app declares in Info.plist).
    @MainActor public static func accessories() -> [AccessoryDescription] {
        EAAccessoryManager.shared().connectedAccessories.map {
            AccessoryDescription(name: $0.name, manufacturer: $0.manufacturer, model: $0.modelNumber,
                                 serial: $0.serialNumber, firmware: $0.firmwareRevision, hardware: $0.hardwareRevision,
                                 connectionId: Int($0.connectionID), protocols: $0.protocolStrings)
        }
    }

    /// Open a session on [protocolString] to the first connected accessory that speaks it.
    @MainActor public static func open(protocolString: String = META_EA_PROTOCOL) throws -> ClosableByteStream {
        let all = EAAccessoryManager.shared().connectedAccessories
        guard let accessory = all.first(where: { $0.protocolStrings.contains(protocolString) }) else {
            let seen = all.isEmpty ? "none" : all.map { "\($0.name) (\($0.protocolStrings.joined(separator: ",")))" }.joined(separator: "; ")
            throw TransportConnectError(.notPaired, "no connected accessory speaks \(protocolString); iOS shows: \(seen). "
                + "Pair the glasses in Settings > Bluetooth (or the Meta AI app) and keep them unfolded.")
        }
        guard let session = EASession(accessory: accessory, forProtocol: protocolString),
              let input = session.inputStream, let output = session.outputStream else {
            throw TransportConnectError(.noAnswer, "iOS would not open \(protocolString) on \(accessory.name); "
                + "another app (Meta AI) may hold the session. Close it and retry.")
        }
        return AppleStreamPair(input: input, output: output, owner: session)
    }

    /// A Transport for GlassesConnection over iAP2.
    public static func transport(protocolString: String = META_EA_PROTOCOL, wireLog: WireLog? = nil,
                                 tap: RawByteTap? = nil) -> OpenedStreamTransport {
        OpenedStreamTransport(name: "iAP2 \(protocolString)", wireLog: wireLog, tap: tap) {
            try await MainActor.run { try open(protocolString: protocolString) }
        }
    }
}
#endif
