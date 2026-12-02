import Foundation

/// What the glasses report about themselves when asked (IDENTITY_REQUEST 0x3000). Read-only: no owner change.
public struct GlassesIdentityReport {
    public let serial: String
    public let certDer: [UInt8]
    public let registration: [UInt8]
    public let secondaryCert: [UInt8]
}

/// Asks the glasses who they are over an open DataX connection and returns their answer.
/// Sends only IDENTITY_REQUEST on a fresh svc36 channel; it never starts a change of owner.
/// The parts of a DataX connection the identity probe uses; a seam so tests can watch every send.
public protocol IdentityProbeConnection: AnyObject {
    func openChannel(_ serviceId: Int) -> Int
    func send(_ channelId: Int, _ payload: [UInt8], messageType: Int?, serviceId: Int?) async throws
    func receive() async throws -> DataXMessage
    func pushback(_ messages: [DataXMessage])
}

extension DataXConnection: IdentityProbeConnection {}

public func requestGlassesIdentity(_ connection: any IdentityProbeConnection, millis: Int64 = 20_000) async throws -> GlassesIdentityReport {
    let channel = connection.openChannel(ServiceIdValue.identity)
    try await connection.send(channel, [], messageType: 0x3000, serviceId: ServiceIdValue.identity)
    let mirror = DataXConnection.mirror(channel)
    let deadline = monotonicNanos() + UInt64(millis) * 1_000_000
    var deferred: [DataXMessage] = []
    defer { connection.pushback(deferred) }
    while true {
        let now = monotonicNanos()
        guard now < deadline else { throw ProvisioningError("timed out awaiting IDENTITY_RESPONSE") }
        let left = deadline - now
        let message: DataXMessage? = try await withThrowingTaskGroup(of: DataXMessage?.self) { group in
            group.addTask { try await connection.receive() }
            group.addTask { try await Task.sleep(nanoseconds: left); return nil }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        guard let message else { continue }
        if message.info.messageType == 0x3001 {
            let id = try DeviceIdentity.decode(message.payload)
            return GlassesIdentityReport(serial: id.serial, certDer: id.certDer, registration: id.registration, secondaryCert: id.secondaryCert)
        }
        if message.info.flags.hasError, message.info.channelId == mirror {
            throw ProvisioningError(String(format: "glasses answered status 0x%04x to IDENTITY_REQUEST", message.info.errorId))
        }
        deferred.append(message)
    }
}

/// Lets a WebLoginSource (sealed Meta login) feed provisioning.
public struct WebLoginTokenSource: ProvisioningTokenSource {
    public let source: WebLoginSource
    public init(_ source: WebLoginSource) { self.source = source }
    public func get() async throws -> Token { try source.get() }
    public func forget(_ token: Token) { source.forget(token) }
}
