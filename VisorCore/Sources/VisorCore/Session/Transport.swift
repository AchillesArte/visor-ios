import Foundation

/// One link to the glasses that carries whole SDUs. Ported from core/transport/Transport.kt.
public protocol Transport: AnyObject {
    /// Open the link. Throws [TransportConnectError] with a reason if it will not open.
    func connect() async throws
    /// Send one SDU.
    func send(_ frame: [UInt8]) async throws
    /// Return exactly one SDU. Waits until a whole one arrives.
    func receive() async throws -> [UInt8]
    /// Close the link, and end any read waiting on it. Safe to call twice.
    func close()
    /// The handshake is done: a leading bit 7 now starts a COMMAND frame, not a bare DataX message.
    func handshakeDone()
}

public extension Transport {
    func handshakeDone() {}
}

/// The peer closed the link, or this end did.
public struct TransportClosedError: Error, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// Why a link would not open.
public enum ConnectFailure: String, Equatable, CaseIterable {
    case bluetoothUnsupported = "BLUETOOTH_UNSUPPORTED"
    case bluetoothOff = "BLUETOOTH_OFF"
    case permissionRefused = "PERMISSION_REFUSED"
    case badAddress = "BAD_ADDRESS"
    case notPaired = "NOT_PAIRED"
    case noAnswer = "NO_ANSWER"
}

/// The link would not open, and [failure] says what a person could do about it.
public struct TransportConnectError: Error, Equatable {
    public let failure: ConnectFailure
    public let message: String
    public init(_ failure: ConnectFailure, _ message: String) { self.failure = failure; self.message = message }
}

/// Where the session's random bytes and ephemeral keys come from. Tests inject a recorded stream.
public protocol RandomSource: AnyObject {
    func bytes(_ count: Int) -> [UInt8]
    func ephemeral() -> EphemeralKeyPair
}

public final class SystemRandom: RandomSource {
    public init() {}
    public func bytes(_ count: Int) -> [UInt8] {
        var g = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &g) }
    }
    public func ephemeral() -> EphemeralKeyPair { Ecdh.generateEphemeral() }
}

public extension LinkUuid {
    /// A version 4 uuid from [random]'s next 16 bytes, as Java's `UUID.randomUUID` builds one.
    static func random(using random: RandomSource) -> [UInt8] {
        var b = random.bytes(16)
        b[6] = (b[6] & 0x0F) | 0x40
        b[8] = (b[8] & 0x3F) | 0x80
        return b
    }
}
