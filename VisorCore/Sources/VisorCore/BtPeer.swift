/// svc41109, bt_peer_connection, on a channel the phone opens on the Display and on the band; a BleAddr is
/// {1 type, 2 addr}. Ported from core/protocol/BtPeer.kt.
@inline(__always) private func int32(_ v: Int64) -> Int { Int(Int32(truncatingIfNeeded: v)) }

public enum BtPeer {
    public static let SERVICE = 41109

    public static let GET_BLE_PAIRING_INFO = 1
    public static let BLE_PAIRING_INFO = 2
    public static let ENABLE_PAIRING_MODE = 3
    public static let PAIRING_MODE_READY = 4
    public static let PAIR = 5
    public static let PAIRING_EVENT = 6
    public static let CONNECT = 7
    public static let CONNECTION_EVENT = 8
    public static let DISCONNECT = 9
    public static let ACTIVE_LINK = 11
    public static let SET_PREFERRED_LINK = 12
    public static let TOPOLOGY_EVENT = 13

    /// A DataX error id on this service.
    public static let ALREADY_PAIRED = 0xEF01

    public static let JUST_WORKS = 0
    public static let TOPOLOGY_SWITCHING = 0
    public static let PAIRED = 0
    public static let CONNECTED = 3
    public static let DISCONNECTED = 5
    public static let TOPOLOGY_START = 1
    public static let TOPOLOGY_END = 2
    public static let TOPOLOGY_PAIR_AND_CONNECT = 1
    public static let TOPOLOGY_CONNECT = 2

    public static let LINK_RELAY = 1
    public static let LINK_DIRECT = 2

    /// ConnectionState {1 peerIdentityAddr, 2 isConnected, 3 peerKeyHint}.
    public struct Peer: Equatable { public let identity: [UInt8]; public let connected: Bool }

    /// ActiveLink {1 link, 2 peerIdentityAddr, 3 peerKeyHint}.
    public struct ActiveLink: Equatable { public let link: Int; public let identity: [UInt8] }

    /// BLE_PAIRING_INFO {1 bleIdentityAddr, 2 methods, 3 pairedPeers, 4 capabilities, 5 activeLink, 7 RPA}.
    public struct PairingInfo: Equatable {
        public let identity: [UInt8]
        public let methods: [Int]
        public let peers: [Peer]
        public let capabilities: [Int]
        public let links: [ActiveLink]
        public let rpa: [UInt8]

        /// Whether `bleAddr` is among the peers this side has paired.
        public func lists(_ bleAddr: [UInt8]) -> Bool { peers.contains { BtPeer.sameAddress($0.identity, bleAddr) } }
    }

    /// PAIRING_MODE_READY {1 bleIdentityAddr, 2 bleAdvAddr, 3 supportedPairingMethods}.
    public struct PairingModeReady: Equatable { public let identity: [UInt8]; public let advertising: [UInt8] }

    /// PAIRING_EVENT {1 event, 2 peerIdentityAddr}.
    public struct PairingEvent: Equatable { public let event: Int; public let identity: [UInt8] }

    /// CONNECTION_EVENT {1 event, 2 peerIdentityAddr, 3 error}.
    public struct ConnectionEvent: Equatable { public let event: Int; public let identity: [UInt8] }

    public static func getPairingInfo() -> [UInt8] { [] }

    /// ENABLE_PAIRING_MODE {1 peerIdentityAddr, 2 useForce, 4 peerResolvablePrivateAddr}: both addresses always go.
    public static func enablePairingMode(peerIdentity: [UInt8], force: Bool, peerRpa: [UInt8]) throws -> [UInt8] {
        try Wire.fieldBytes(1, peerIdentity) + (force ? Wire.fieldVarint(2, 1) : []) + Wire.fieldBytes(4, peerRpa)
    }

    /// PAIR {1 pairingMethod JUST_WORKS (left out), 2 bleIdentityAddr, 3 bleAdvAddr, 4 peerKeyHint}.
    public static func pair(identity: [UInt8], advertising: [UInt8], keyHint: [UInt8]) throws -> [UInt8] {
        try Wire.fieldBytes(2, identity) + Wire.fieldBytes(3, advertising) + Wire.fieldBytes(4, keyHint)
    }

    /// CONNECT {1 bleIdentityAddr, 2 peerKeyHint}.
    public static func connect(identity: [UInt8], keyHint: [UInt8]) throws -> [UInt8] {
        try Wire.fieldBytes(1, identity) + Wire.fieldBytes(2, keyHint)
    }

    /// DISCONNECT {1 bleIdentityAddr, 2 peerKeyHint}.
    public static func disconnect(identity: [UInt8], keyHint: [UInt8]) throws -> [UInt8] {
        try Wire.fieldBytes(1, identity) + Wire.fieldBytes(2, keyHint)
    }

    /// SetPreferredLink {1 link, 2 the peer's identity (a BleAddr), 3 its key hint}.
    public static func setPreferredLink(link: Int, identity: [UInt8], keyHint: [UInt8]) throws -> [UInt8] {
        try Wire.fieldVarint(1, Int64(Int32(truncatingIfNeeded: link))) + Wire.fieldBytes(2, identity) + Wire.fieldBytes(3, keyHint)
    }

    /// TOPOLOGY_EVENT {1 peerIdentityAddr, 2 peerKeyHint, 3 uuid, 4 event, 5 type}; an empty address or hint is left
    /// out. `uuid` is the 16 bytes of Kotlin `UUID.toBytes()` (most significant first).
    public static func topologyEvent(peerIdentity: [UInt8], keyHint: [UInt8], uuid: [UInt8], event: Int, type: Int) throws -> [UInt8] {
        guard uuid.count == 16 else { throw ProtocolError.invalidArgument("uuid must be 16 bytes, got \(uuid.count)") }
        return try (peerIdentity.isEmpty ? [] : Wire.fieldBytes(1, peerIdentity))
            + (keyHint.isEmpty ? [] : Wire.fieldBytes(2, keyHint))
            + Wire.fieldBytes(3, uuid) + Wire.fieldVarint(4, Int64(Int32(truncatingIfNeeded: event)))
            + Wire.fieldVarint(5, Int64(Int32(truncatingIfNeeded: type)))
    }

    public static func pairingInfo(_ payload: [UInt8]) throws -> PairingInfo {
        let f = try Wire.parse(payload)
        let methods = try enums(f, 2)
        let peers = try f.repeatedBytes(3).map { raw -> Peer in let p = try Wire.parse(raw); return Peer(identity: p.bytes(1), connected: p.varint(2) != 0) }
        let capabilities = try enums(f, 4)
        let links = try f.repeatedBytes(5).map { raw -> ActiveLink in let l = try Wire.parse(raw); return ActiveLink(link: int32(l.varint(1)), identity: l.bytes(2)) }
        return PairingInfo(identity: f.bytes(1), methods: methods, peers: peers, capabilities: capabilities, links: links, rpa: f.bytes(7))
    }

    public static func pairingModeReady(_ payload: [UInt8]) throws -> PairingModeReady {
        let f = try Wire.parse(payload)
        return PairingModeReady(identity: f.bytes(1), advertising: f.bytes(2))
    }

    public static func pairingEvent(_ payload: [UInt8]) throws -> PairingEvent {
        let f = try Wire.parse(payload)
        return PairingEvent(event: int32(f.varint(1)), identity: f.bytes(2))
    }

    public static func connectionEvent(_ payload: [UInt8]) throws -> ConnectionEvent {
        let f = try Wire.parse(payload)
        return ConnectionEvent(event: int32(f.varint(1)), identity: f.bytes(2))
    }

    /// The address bytes of a BleAddr, least significant first.
    public static func address(_ bleAddr: [UInt8]) throws -> [UInt8] { try Wire.parse(bleAddr).bytes(2) }

    /// Whether two BleAddr name the same address, whatever type each gives. Malformed input is false.
    public static func sameAddress(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard let x = try? address(a), !x.isEmpty, let y = try? address(b) else { return false }
        return x == y
    }

    // A repeated enum, packed or not: the unpacked values first, then each packed run, as Kotlin builds it.
    private static func enums(_ f: Wire.Fields, _ n: Int) throws -> [Int] {
        var out = f.repeatedVarints(n).map(int32)
        for packed in f.repeatedBytes(n) {
            var at = 0
            while at < packed.count {
                let v = try Wire.decodeVarint(packed, at)
                out.append(int32(Int64(bitPattern: v.value)))
                at = v.offset
            }
        }
        return out
    }
}
