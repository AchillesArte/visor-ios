/// The reconnect channel binding svc36 trust signs. Ported from core/protocol/Binding.kt.
public struct HandshakeBinding {
    public let glChallenge: [UInt8]
    public let mySeed: [UInt8]
    /// The glasses' RequestEncryption pubkey, 64 bytes `x ‖ y`.
    public let glReqPub: [UInt8]
    public let myPub: [UInt8]

    public init(glChallenge: [UInt8], mySeed: [UInt8], glReqPub: [UInt8], myPub: [UInt8]) {
        self.glChallenge = glChallenge; self.mySeed = mySeed; self.glReqPub = glReqPub; self.myPub = myPub
    }

    /// `SHA256(SHA256(glChallenge ‖ glReqPub) ‖ SHA256(mySeed ‖ myPub))`.
    public func txChallenge() -> [UInt8] {
        SHA256.hash(SHA256.hash(glChallenge + glReqPub) + SHA256.hash(mySeed + myPub))
    }
}
