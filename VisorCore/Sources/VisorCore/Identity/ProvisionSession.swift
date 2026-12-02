import Foundation

public protocol ProvisioningTokenSource {
    func get() async throws -> Token
    func forget(_ token: Token)
}

public enum ProvisionStep: String {
    case token = "TOKEN"
    case connect = "CONNECT"
    case secureLink = "SECURE_LINK"
    case identity = "IDENTITY"
    case skipChallenge = "SKIP_CHALLENGE"
    case pairRequest = "PAIR_REQUEST"
    case startChangeOwner = "START_CHANGE_OWNER"
    case pressButton = "PRESS_BUTTON"
    case pair = "PAIR"
    case finishChangeOwner = "FINISH_CHANGE_OWNER"
}

public struct ProvisioningResult {
    public let serial: String
    public let keyPem: [UInt8]
    public let reusedKey: Bool
    public let deviceCert: [UInt8]
    public let deviceEcPublicKey: [UInt8]?
}

/// Change owner over the supplied link using the user's token and a backend-signed receipt.
public func provision(transport: Transport, source: any ProvisioningTokenSource,
                      http: any HttpPost, existingKeyPem: [UInt8]? = nil,
                      hardwareAppToken: String = ProcessInfo.processInfo.environment["VISOR_META_HW_TOKEN"] ?? "",
                      onLink: (String) -> Void = { _ in },
                      onStep: @escaping (ProvisionStep) -> Void = { _ in }) async throws -> ProvisioningResult {
    try await provision(transport: transport, source: source, http: http, existingKeyPem: existingKeyPem,
                        hardwareAppToken: hardwareAppToken, random: SystemRandom(),
                        onLink: onLink, onStep: onStep)
}

func provision(transport: Transport, source: any ProvisioningTokenSource, http: any HttpPost,
               existingKeyPem: [UInt8]?, hardwareAppToken: String, random: RandomSource,
               onLink: (String) -> Void, onStep: @escaping (ProvisionStep) -> Void) async throws -> ProvisioningResult {
    let pem = existingKeyPem ?? makeOwnerKeyPem(Array(random.ephemeral().privateKey.rawRepresentation))
    let key = try readPrivateKeyPem(pem)
    onStep(.token)
    let token = try await source.get()
    let backend = PairingBackend(token: token, hardwareAppToken: hardwareAppToken, http: http)
    do {
        defer { transport.close() }
        onStep(.connect)
        try await transport.connect()
        onStep(.secureLink)
        let link = SecureLink(transport: transport, random: random)
        try await withLinkDeadline(transport, GlassesSession.Timing().linkSetupReadMillis,
                                   "the glasses stopped answering during link setup") { try await link.open() }
        onLink(link.handshake)
        let connection = DataXConnection(link: link, registry: ChannelRegistry())
        let reader = try connection.startReader()
        let change: (Receipt, DeviceIdentity)
        do {
            change = try await ProvisioningFlow(connection, backend, key.publicKey, onStep).run()
        } catch {
            transport.close()
            reader.cancel()
            await reader.value
            throw error
        }
        transport.close()
        reader.cancel()
        await reader.value
        return result(receipt: change.0, identity: change.1, pem: pem, reusedKey: existingKeyPem != nil)
    } catch let ended as SessionEnded {
        source.forget(token)
        throw ended
    }
}

private func makeOwnerKeyPem(_ scalar: [UInt8]) -> [UInt8] {
    // SunEC's PKCS#8 layout for a P-256 scalar.
    let der = hexBytes("3041020100301306072a8648ce3d020106082a8648ce3d030107042730250201010420") + scalar
    let base64 = Array(javaBase64Encode(der).utf8)
    let body = stride(from: 0, to: base64.count, by: 64).map { start in
        String(decoding: base64[start..<min(start + 64, base64.count)], as: UTF8.self)
    }.joined(separator: "\n")
    return Array("-----BEGIN PRIVATE KEY-----\n\(body)\n-----END PRIVATE KEY-----\n".utf8)
}

private func result(receipt: Receipt, identity: DeviceIdentity, pem: [UInt8], reusedKey: Bool) -> ProvisioningResult {
    let info = receipt.info
    let serial = info["serial"]?.contentOrNull ?? ""
    let extra = info["additional_data"]
    let object = extra?.object ?? (try? KJson.parse(extra?.contentOrNull ?? ""))?.object
    let deviceKey = object?["device_ec_public_key"]?.contentOrNull
        .flatMap { javaBase64Decode(Array($0.utf8)) }.flatMap(rawPublicKey)
    return ProvisioningResult(serial: serial.isEmpty ? identity.serial : serial,
                              keyPem: pem, reusedKey: reusedKey,
                              deviceCert: identity.certDer, deviceEcPublicKey: deviceKey)
}

private enum OwnerExchange: Int {
    case identityRequest = 0x3000
    case identityResponse = 0x3001
    case skipChallenge = 0x2000
    case skipChallengeAck = 0x2001
    case startChangeOwnerRequest = 0x2002
    case startChangeOwnerResponse = 0x2003
    case finishChangeOwnerRequest = 0x2004
    case finishChangeOwnerResponse = 0x2005

    var name: String {
        switch self {
        case .identityRequest: return "IDENTITY_REQUEST"
        case .identityResponse: return "IDENTITY_RESPONSE"
        case .skipChallenge: return "SKIP_CHALLENGE"
        case .skipChallengeAck: return "SKIP_CHALLENGE_ACK"
        case .startChangeOwnerRequest: return "START_CHANGE_OWNER_REQ"
        case .startChangeOwnerResponse: return "START_CHANGE_OWNER_RESP"
        case .finishChangeOwnerRequest: return "FINISH_CHANGE_OWNER_REQ"
        case .finishChangeOwnerResponse: return "FINISH_CHANGE_OWNER_RESP"
        }
    }
}

final class ProvisioningFlow {
    private let connection: DataXConnection
    private let backend: PairingBackend
    private let appPubkey: [UInt8]
    private let onStep: (ProvisionStep) -> Void
    private let channel: Int
    private var first = true

    init(_ connection: DataXConnection, _ backend: PairingBackend, _ appPubkey: [UInt8],
         _ onStep: @escaping (ProvisionStep) -> Void) {
        self.connection = connection
        self.backend = backend
        self.appPubkey = appPubkey
        self.onStep = onStep
        channel = connection.openChannel(ServiceIdValue.identity)
    }

    private func send(_ type: OwnerExchange, _ payload: [UInt8] = []) async throws {
        try await connection.send(channel, payload, messageType: type.rawValue,
                                  serviceId: first ? ServiceIdValue.identity : nil)
        first = false
    }

    private func waitFor(_ type: OwnerExchange, millis: Int64 = 20_000,
                         slow: (() -> Void)? = nil) async throws -> [UInt8] {
        let start = monotonicNanos()
        let deadline = start + UInt64(millis) * 1_000_000
        let slowAt = start + 3_000_000_000
        var notifySlow = slow != nil
        let mirror = DataXConnection.mirror(channel)
        while true {
            try Task.checkCancellation()
            let now = monotonicNanos()
            guard now < deadline else { throw ProvisioningError("timed out awaiting \(type.name)") }
            if notifySlow, now >= slowAt {
                notifySlow = false
                slow?()
            }
            let limit = notifySlow ? min(slowAt, deadline) : deadline
            guard let message = try await receive(until: limit - now) else { continue }
            if message.info.messageType == type.rawValue { return message.payload }
            if message.info.flags.hasError, message.info.channelId == mirror {
                if message.info.errorId == 0x1042 { throw WrongOwnerError() }
                throw ProvisioningError(String(format: "glasses answered status 0x%04x while awaiting %@",
                                               message.info.errorId, type.name))
            }
        }
    }

    private func receive(until nanoseconds: UInt64) async throws -> DataXMessage? {
        try await withThrowingTaskGroup(of: DataXMessage?.self) { group in
            group.addTask { try await self.connection.receive() }
            group.addTask { try await Task.sleep(nanoseconds: nanoseconds); return nil }
            defer { group.cancelAll() }
            if let message = try await group.next() ?? nil { return message }
            // A frame arriving with the slow-notice timer can already belong to
            // the reader task. Return it if the reader took it before cancellation.
            group.cancelAll()
            do { return try await group.next() ?? nil }
            catch is CancellationError { return nil }
        }
    }

    private func backendCall(_ call: @escaping () throws -> Receipt) async throws -> Receipt {
        try Task.checkCancellation()
        let receipt = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result(catching: call))
            }
        }
        try Task.checkCancellation()
        return receipt
    }

    func run() async throws -> (Receipt, DeviceIdentity) {
        onStep(.identity)
        try await send(.identityRequest)
        let identity = try DeviceIdentity.decode(await waitFor(.identityResponse))
        guard !identity.certDer.isEmpty else {
            throw ProvisioningError("the glasses sent no device certificate, and a registration package of \(identity.registration.count) bytes")
        }

        onStep(.skipChallenge)
        try await send(.skipChallenge)
        let nonce = try Wire.parse(await waitFor(.skipChallengeAck)).bytes(1)

        onStep(.pairRequest)
        let pending = try await backendCall {
            try self.backend.pairRequest(certDer: identity.certDer, serial: identity.serial,
                                         deviceNonce: nonce, appPubkey: self.appPubkey,
                                         secondaryCert: identity.secondaryCert)
        }

        onStep(.startChangeOwner)
        try await send(.startChangeOwnerRequest, pending.encode())
        let devicePending = try Receipt.decode(await waitFor(.startChangeOwnerResponse, millis: 90_000) {
            self.onStep(.pressButton)
        })

        onStep(.pair)
        let final = try await backendCall { try self.backend.pair(devicePending) }

        onStep(.finishChangeOwner)
        try await send(.finishChangeOwnerRequest, final.encode())
        _ = try await waitFor(.finishChangeOwnerResponse)
        return (final, identity)
    }
}
