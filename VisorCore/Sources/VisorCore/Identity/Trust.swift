import Foundation

/// The service 36 exchange, installed as the session's trust handler.
public final class IdentityTrustExchange: TrustExchange {
    private let loadKey: () throws -> OwnerKey

    public init(bundle: IdentityBundle) {
        loadKey = { try readPrivateKeyPem(bundle.privateKeyPem) }
    }

    public init(key: OwnerKey) {
        loadKey = { key }
    }

    public func run(_ connection: DataXConnection, _ binding: HandshakeBinding) async throws -> TrustResult {
        try await runTrust(connection, service: ServiceIdValue.identity, credentialType: 0x1000,
                           pushTypes: [0x1000, 0x1001], success: 0x1000, stopOnRefusal: false,
                           readerError: "the trust exchange bounds its wait, and a bounded wait needs the session's " +
                               "reader. Without one, giving up would abandon a read that carries on.") {
            let key = try self.loadKey()
            return try Wire.fieldBytes(1, SHA256.hash(key.publicKey))
                + Wire.fieldBytes(2, key.signDigest(binding.txChallenge()))
                + Wire.fieldVarint(3, 2)
        }
    }
}

/// The app-scoped service 79 exchange. Its status values are distinct from service 36.
public final class ConstellationTrustExchange: TrustExchange {
    private let key: OwnerKey
    private let publicKey: [UInt8]
    private let manifestVersion: Int64
    private let keySalt: [UInt8]

    public init(key: OwnerKey, publicKey: [UInt8], manifestVersion: Int64, keySalt: [UInt8]) {
        self.key = key
        self.publicKey = publicKey
        self.manifestVersion = manifestVersion
        self.keySalt = keySalt
    }

    public func run(_ connection: DataXConnection, _ binding: HandshakeBinding) async throws -> TrustResult {
        try await runTrust(connection, service: 79, credentialType: 1, pushTypes: [1], success: 0, stopOnRefusal: true,
                           readerError: "the trust exchange bounds its wait, which needs the session's reader") {
            try Wire.fieldBytes(1, hintHash(self.publicKey, self.keySalt))
                + Wire.fieldBytes(2, self.key.signDigest(binding.txChallenge()))
                + Wire.fieldVarint(3, self.manifestVersion)
                + Wire.fieldString(5, "acdc-android:8.0.0.0.0")
        }
    }
}

private func runTrust(_ connection: DataXConnection, service: Int, credentialType: Int,
                      pushTypes: Set<Int>, success: Int, stopOnRefusal: Bool, readerError: String,
                      credential: () throws -> [UInt8]) async throws -> TrustResult {
    guard connection.hasReader else {
        throw ProtocolError.invalidArgument(readerError)
    }
    let channel = connection.openChannel(service)
    try await connection.send(channel, credential(), messageType: credentialType, serviceId: service)
    let statusChannel = DataXConnection.mirror(channel)

    // Use a single deadline for both directions. The race joins the cancelled reader
    // before it returns, so the deferred messages cannot escape the pushback.
    let exchange = TrustReception(connection: connection, service: service, pushTypes: pushTypes,
                                  success: success, statusChannel: statusChannel, stopOnRefusal: stopOnRefusal)
    _ = try await withTimeoutOrNil(5_000) { try await exchange.run() }
    return exchange.result
}

/// Only the timeout race's body mutates this state. The caller reads it after that child has joined.
private final class TrustReception {
    let connection: DataXConnection
    let service: Int
    let pushTypes: Set<Int>
    let success: Int
    let statusChannel: Int
    let stopOnRefusal: Bool
    private var txOk = false
    private var rxOk = false
    private var refusal: Int?

    init(connection: DataXConnection, service: Int, pushTypes: Set<Int>, success: Int,
         statusChannel: Int, stopOnRefusal: Bool) {
        self.connection = connection
        self.service = service
        self.pushTypes = pushTypes
        self.success = success
        self.statusChannel = statusChannel
        self.stopOnRefusal = stopOnRefusal
    }

    var result: TrustResult { TrustResult(txOk: txOk, rxOk: rxOk, refusal: refusal) }

    func run() async throws {
        var deferred: [DataXMessage] = []
        defer { connection.pushback(deferred) }
        while !result.complete && !(stopOnRefusal && refusal != nil) {
            try Task.checkCancellation()
            let message = try await connection.receive()
            let info = message.info
            if info.flags.hasError && info.channelId == statusChannel {
                if info.errorId == success { txOk = true }
                else { refusal = info.errorId }
            } else if DataXConnection.hasOriginatorBit(info.channelId),
                      info.serviceId == service, pushTypes.contains(info.messageType) {
                try await connection.sendStatus(DataXConnection.mirror(info.channelId), success)
                rxOk = true
            } else {
                deferred.append(message)
            }
        }
    }
}
