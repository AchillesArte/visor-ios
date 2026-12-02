import Foundation

/// RequestEncryption and EndLinkSetup ride the secure variant of channel 1, bit 15 set.
public let linkSetupChannel = 0x8001

/// Wire values from core/protocol/Constants.kt that the session uses.
public enum FrameTypeValue { public static let data = 0x40; public static let command = 0x80 }
public enum StreamCommandValue {
    public static let open = 0, lost = 1, rejected = 2, noRoute = 3, openToAdvertise = 4, connect = 5, advertisement = 0x80
    public static func name(_ code: Int) -> String? {
        [0: "OPEN", 1: "LOST", 2: "REJECTED", 3: "NO_ROUTE", 4: "OPEN_TO_ADVERTISE", 5: "CONNECT", 0x80: "ADVERTISEMENT"][code]
    }
}
public enum LinkSetupMsgTypeValue { public static let requestEncryption = 1, enableEncryption = 2, endLinkSetup = 0x1000 }
public enum ServiceIdValue { public static let linkSetup = 5, identity = 36, connDeviceLease = 150, wirelessInput = 52822 }

/// SecureLink: the AirShield handshake plus the per-direction frame cipher. The cipher belongs to the session, not to
/// the transport: after a link switch both sides go on with the first link's cipher on the other link.
/// Ported from core/session/SecureLink.kt. Randomness comes from [random] in the Kotlin draw order.
public final class SecureLink: @unchecked Sendable {
    private static let enableChannel = 0x0001
    /// How many frames [open] will read while waiting for the peer's two messages.
    static let handshakeReads = 8
    /// The parameters this side's RequestEncryption and EnableEncryption announce.
    static let ourParameters = 31
    /// The most one frame holds: 256 blocks, less the pad's one byte at least.
    public static let framePlaintext = 256 * 16 - 1

    private let transport: Transport
    private let random: RandomSource
    private let txMutex = AsyncLock()
    private let state = NSLock()

    private var txCrypto: FrameCrypto?
    private var rxCrypto: FrameCrypto?
    /// DATA frames that arrived during the handshake, handled after [open] returns.
    private var pending: [[UInt8]] = []

    /// Channel binding material for the svc36 exchange. Nil until [open] succeeds.
    public private(set) var binding: HandshakeBinding?
    /// The mirror binding the glasses sign in their service 79 push (see PeerTrust.swift). Nil until [open] succeeds.
    public private(set) var peerBinding: PeerBinding?
    /// The code of the last skipped COMMAND frame.
    public private(set) var lastCommand: Int?
    /// What the glasses sent in the handshake, one line. Empty until [open] succeeds.
    public private(set) var handshake = ""
    /// The AirShield version of the peer's RequestEncryption; 0 until [open] succeeds.
    public private(set) var peerAirshieldVersion = 0

    /// Takes relay sub-stream frames (ids 1 to 63) whole, header byte included. Nil drops them.
    public var substreams: (([UInt8]) -> Void)? {
        get { state.lock(); defer { state.unlock() }; return _substreams }
        set { state.lock(); _substreams = newValue; state.unlock() }
    }
    private var _substreams: (([UInt8]) -> Void)?

    private var handshakeQueued = 0
    private var unsealed = 0

    /// The link uuid this side's EndLinkSetup gave the link: a switch to it names it.
    public let linkUuid: [UInt8]

    // Where sealed frames go: this link's transport, or another link's after a switch.
    private var _txTransport: Transport
    private var txTransport: Transport {
        get { state.lock(); defer { state.unlock() }; return _txTransport }
        set { state.lock(); _txTransport = newValue; state.unlock() }
    }

    public init(transport: Transport, random: RandomSource = SystemRandom()) {
        self.transport = transport
        self.random = random
        self._txTransport = transport
        // Kotlin initialises `linkUuid` with the object, before open() draws anything.
        self.linkUuid = LinkUuid.random(using: random)
    }

    /// Run the AirShield handshake and install the per-direction frame ciphers.
    public func open() async throws {
        let keyPair = random.ephemeral()
        let myPublic = keyPair.publicKey64
        let myChallenge = random.bytes(16)
        let mySeed = random.bytes(32)
        let myIv = random.bytes(16)
        let s = random.bytes(4)
        let mySeq = UInt32(s[0]) | UInt32(s[1]) << 8 | UInt32(s[2]) << 16 | UInt32(s[3]) << 24

        try await sendLinkSetup(linkSetupChannel, LinkSetupMsgTypeValue.requestEncryption,
                                RequestEncryption(publicKey: myPublic, challenge: myChallenge,
                                                  supportedParameters: Self.ourParameters).encode())
        try await sendLinkSetup(Self.enableChannel, LinkSetupMsgTypeValue.enableEncryption,
                                EnableEncryption(publicKey: myPublic, seed: mySeed, iv: myIv, base: Int64(mySeq),
                                                 parameters: Self.ourParameters).encode())

        var peerRequest: RequestEncryption?
        var peerEnable: EnableEncryption?
        for _ in 0..<Self.handshakeReads {
            let sdu = try await transport.receive()
            if !sdu.isEmpty && (Int(sdu[0]) & Framing.typeMask) == FrameTypeValue.data {
                pending.append(sdu)
                continue
            }
            let info = try Header.parse(sdu)
            let payload = Array(sdu[info.headerLen...])
            switch info.messageType {
            case LinkSetupMsgTypeValue.requestEncryption: peerRequest = try RequestEncryption.decode(payload)
            case LinkSetupMsgTypeValue.enableEncryption: peerEnable = try EnableEncryption.decode(payload)
            default: break
            }
            if peerRequest != nil && peerEnable != nil { break }
        }

        handshakeQueued = pending.count
        guard let request = peerRequest, let enable = peerEnable else {
            throw SessionError.handshake("handshake: missing RequestEncryption / EnableEncryption from peer")
        }
        transport.handshakeDone()

        let secret = try Ecdh.computeSharedSecret(keyPair.privateKey, peerPublic64: enable.publicKey)
        binding = HandshakeBinding(glChallenge: request.challenge, mySeed: mySeed, glReqPub: request.publicKey, myPub: myPublic)
        peerBinding = PeerBinding(myChallenge: myChallenge, myPub: myPublic, glSeed: enable.seed, glEnablePub: enable.publicKey)

        let multikey = (Self.ourParameters & request.supportedParameters & enable.parameters & Kdf.multikeyFlag) != 0
        let rxKeys = Kdf.deriveDirectionKeys(ecdhSecret: secret, nonce: myChallenge, seed: enable.seed, preambleIv: enable.iv,
                                             multikey: multikey, quirks: enable.quirks)
        let txKeys = Kdf.deriveDirectionKeys(ecdhSecret: secret, nonce: request.challenge, seed: mySeed, preambleIv: myIv,
                                             multikey: multikey, quirks: request.quirks)
        rxCrypto = try FrameCrypto(keys: rxKeys, initSeq: UInt32(truncatingIfNeeded: enable.base), quirks: enable.quirks)
        txCrypto = try FrameCrypto(keys: txKeys, initSeq: mySeq, quirks: request.quirks)
        handshake = describe(request, enable, multikey)
        peerAirshieldVersion = request.airshieldVersion
    }

    private func describe(_ r: RequestEncryption, _ e: EnableEncryption, _ multikey: Bool) -> String {
        let rp = r.hasSupportedParameters ? String(r.supportedParameters) : "absent"
        let ep = e.hasParameters ? String(e.parameters) : "absent"
        return "peer RequestEncryption supportedParameters=\(rp) ellipticCurve=\(r.ellipticCurve) " +
            "quirks=\(r.quirks) airshieldVersion=\(r.airshieldVersion) keyHints=\(r.keyHint.count); " +
            "peer EnableEncryption parameters=\(ep) quirks=\(e.quirks) base=\(e.base) " +
            "phasedLinkSetupSupported=\(e.phasedLinkSetupSupported) " +
            "supportedLinkSetupServices=\(e.supportedLinkSetupServices) " +
            "linkSwitchVersionSupported=\(e.linkSwitchVersionSupported); " +
            "publicKeysEqual=\(r.publicKey == e.publicKey) multikey=\(multikey) " +
            "queuedDuringHandshake=\(handshakeQueued)"
    }

    /// Send EndLinkSetup as the first encrypted DATA frame: as the main link, or as one kept ready for a switch.
    public func finishLinkSetup(main: Bool = true) async throws {
        let body = try EndLinkSetup.encode(state: main ? EndLinkSetup.main : EndLinkSetup.ready,
                                           streamUuid: LinkUuid.random(using: random), linkUuid: linkUuid)
        let sdu = Header.build(channelId: linkSetupChannel, dataLen: body.count, serviceId: nil,
                               messageType: LinkSetupMsgTypeValue.endLinkSetup) + body
        try await sealAndSend(sdu)
    }

    public func send(_ plaintext: [UInt8]) async throws { try await sealAndSend(plaintext) }

    /// Send a relay sub-stream frame as it is, between whole messages of this link's own stream.
    public func sendRaw(_ sdu: [UInt8]) async throws {
        try await txMutex.withLock { try await txTransport.send(sdu) }
    }

    /// Send every later frame on [to], sealed under this link's cipher.
    public func moveTx(to: Transport) { txTransport = to }

    /// The next frame on this link's own transport, those the handshake held back first.
    public func nextSdu() async throws -> [UInt8] {
        state.lock()
        if !pending.isEmpty { let f = pending.removeFirst(); state.unlock(); return f }
        state.unlock()
        return try await transport.receive()
    }

    /// The plaintext of [sdu] under this link's cipher, from whichever transport carried it; nil for a COMMAND frame.
    public func open(_ sdu: [UInt8]) throws -> [UInt8]? {
        guard let crypto = rxCrypto else { throw SessionError.illegalState("link not open") }
        let frame = try Framing.unpack(sdu)
        if frame.streamId != 0 {
            substreams?(sdu)
            return nil
        }
        if frame.type != FrameTypeValue.data {
            lastCommand = frame.body.first.map { Int($0) }
            return nil
        }
        return try unseal(crypto, frame.streamId, frame.body)
    }

    /// The next DATA frame's plaintext on this link's own transport.
    public func receive() async throws -> [UInt8] {
        while true { if let p = try open(try await nextSdu()) { return p } }
    }

    private func unseal(_ crypto: FrameCrypto, _ stream: Int, _ body: [UInt8]) throws -> [UInt8] {
        let index = unsealed
        unsealed += 1
        do {
            return try crypto.unseal(body)
        } catch let error as AuthenticationError {
            let origin = index < handshakeQueued ? "queued during the handshake" : "after the handshake"
            throw AuthenticationError(message: "\(error.message) (frame \(index), stream \(stream), \(origin))")
        }
    }

    /// A link setup message: a DataX message sent directly as the SDU, no AirShield byte.
    private func sendLinkSetup(_ channelId: Int, _ messageType: Int, _ protobuf: [UInt8]) async throws {
        // The serviceId tag goes on the first message of the exchange only, per the capture.
        let serviceId: Int? = messageType == LinkSetupMsgTypeValue.requestEncryption ? ServiceIdValue.linkSetup : nil
        let sdu = Header.build(channelId: channelId, dataLen: protobuf.count, serviceId: serviceId, messageType: messageType) + protobuf
        try await txMutex.withLock { try await transport.send(sdu) }
    }

    /// Seal and send under one lock. A message longer than one frame runs on into the next frames.
    private func sealAndSend(_ plaintext: [UInt8]) async throws {
        try await txMutex.withLock {
            guard let crypto = txCrypto else { throw SessionError.illegalState("link not open") }
            var at = 0
            repeat {
                let end = min(plaintext.count, at + Self.framePlaintext)
                let sealed = try crypto.seal(Array(plaintext[at..<end]))
                try await txTransport.send(Framing.pack(frameTypeValue: FrameTypeValue.data, streamId: 0, body: sealed))
                at = end
            } while at < plaintext.count
        }
    }
}
