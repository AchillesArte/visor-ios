import Foundation

// The reply half of core/connection/Nexus.kt: svc78, the Display's connectivity service.

public enum NexusReply: Equatable, CustomStringConvertible {
    case message(type: Int, payload: [UInt8])
    case status(Int32)

    public var description: String {
        switch self {
        case let .message(type, payload): return "type \(type) " + Thrift.hex(payload)
        case let .status(s):
            // Java's %04x of an Int: at least four hex digits of its 32-bit pattern.
            let h = String(UInt32(bitPattern: s), radix: 16)
            return "status 0x" + String(repeating: "0", count: max(0, 4 - h.count)) + h
        }
    }
}

public enum NexusIds {
    public static let SERVICE = 78
    public static let ENTER_PAIRING_MODE = 4128
    public static let EXIT_PAIRING_MODE = 4144
    public static let CHECK_CONNECTED_TELEPHONY = 8192
    public static let CONNECTION_STATUS_TELEPHONY = 8193
    /// Empty: the Display's default classic device.
    public static let CONNECT_TELEPHONY = 8197
    // BluetoothConnectionStatus.status.
    public static let CONNECTED = 1
    public static let DISCONNECTED = 3
    public static let OK: Int32 = 0
    public static let ANSWER_MS: Int64 = 5_000

    /// BluetoothConnectionStatus field 1 from a CONNECTION_STATUS_TELEPHONY answer; nil for any other reply.
    public static func telephony(_ reply: NexusReply?) -> Int32? {
        guard case let .message(type, payload)? = reply, type == CONNECTION_STATUS_TELEPHONY,
              let fields = try? Wire.parse(payload) else { return nil }
        return Int32(truncatingIfNeeded: fields.varint(1))
    }

    /// Whether [reply] is the bare OK status.
    public static func ok(_ reply: NexusReply?) -> Bool {
        if case let .status(s)? = reply { return s == OK }
        return false
    }
}
