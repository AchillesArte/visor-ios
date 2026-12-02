import Crypto

/// P-256 ECDSA verification over a digest as given (Java NONEwithECDSA), kept apart from files that use VisorCore's SHA256.
func p256VerifyDigest(signature: [UInt8], digest: [UInt8], publicKey64: [UInt8]) -> Bool {
    guard let key = try? P256.Signing.PublicKey(rawRepresentation: publicKey64),
          let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
    return key.isValidSignature(sig, for: RawDigest(bytes: digest))
}
