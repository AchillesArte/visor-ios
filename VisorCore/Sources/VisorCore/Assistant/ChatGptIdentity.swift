import Foundation
import _CryptoExtras

enum ChatGptIdentity {
    private struct Token {
        let claims: KJson
        let keyID: String
        let signedBytes: Data
        let signature: Data

        init?(_ jwt: String) {
            let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3,
                  let header = Self.decode(parts[0]), header["alg"]?.content == "RS256",
                  let keyID = header["kid"]?.contentOrNull, let claims = Self.decode(parts[1]),
                  let signature = ChatGptPlan.decode64(parts[2]) else { return nil }
            self.claims = claims
            self.keyID = keyID
            self.signature = signature
            signedBytes = Data((parts[0] + "." + parts[1]).utf8)
        }

        private static func decode(_ part: String) -> KJson? {
            ChatGptPlan.decode64(part).flatMap { ChatGptPlan.json(Array($0)) }
        }

        func matches(client: String, nonce: String, now: Date) -> Bool {
            let audience = claims["aud"]?.array?.compactMap(\.contentOrNull) ?? [claims["aud"]?.contentOrNull ?? ""]
            guard claims["iss"]?.content == ChatGptPlan.issuer, claims["nonce"]?.content == nonce,
                  audience.contains(client), audience.count == 1 || claims["azp"]?.content == client,
                  let expires = Double(claims["exp"]?.content ?? ""), expires.isFinite else { return false }
            return expires > now.timeIntervalSince1970
        }
    }

    static func check(_ jwt: String, client: String, nonce: String, now: Date, http: ChatGptPlan.HTTP) throws -> KJson {
        let failure = ChatGptPlan.PlanError("ChatGPT returned an unverifiable identity.")
        guard let token = Token(jwt), token.matches(client: client, nonce: nonce, now: now) else { throw failure }
        let reply = try http("GET", ChatGptPlan.issuer + "/.well-known/jwks.json", KMap(), [])
        guard let key = publicKey(reply, id: token.keyID),
              key.isValidSignature(.init(rawRepresentation: token.signature),
                                   for: token.signedBytes, padding: .insecurePKCS1v1_5) else { throw failure }
        return token.claims
    }

    private static func publicKey(_ reply: HttpReply, id: String) -> _RSA.Signing.PublicKey? {
        guard reply.status == 200, let keys = ChatGptPlan.json(reply.body)?["keys"]?.array,
              let key = keys.first(where: { $0["kid"]?.content == id && $0["kty"]?.content == "RSA" }),
              let modulus = key["n"]?.contentOrNull.flatMap(ChatGptPlan.decode64),
              let exponent = key["e"]?.contentOrNull.flatMap(ChatGptPlan.decode64) else { return nil }
        return try? _RSA.Signing.PublicKey(n: modulus, e: exponent)
    }
}
