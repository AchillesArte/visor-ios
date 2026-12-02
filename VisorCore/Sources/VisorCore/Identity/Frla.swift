import Foundation

/// The FRLA exchange reached Meta, and Meta refused it.
public final class LoginRefused: TokenError {}

public struct FrlaLogin {
    private static let url = "https://ar.graph.meta.com/login"
    private let auth: MetaAuthPost
    private let appToken: String
    private let nextUUID: () -> UUID

    public init(http: any HttpPost = URLSessionHttpPost.shared, credentials: MetaAppCredentials = .init()) {
        self.init(http: http, credentials: credentials, nextUUID: UUID.init)
    }

    init(http: any HttpPost, credentials: MetaAppCredentials, nextUUID: @escaping () -> UUID) {
        auth = MetaAuthPost(http: http)
        appToken = credentials.ar
        self.nextUUID = nextUUID
    }

    public func exchangeFrla(_ frla: String) throws -> Token {
        guard !appToken.isEmpty else {
            throw TokenError("This build has no Meta app token. Set VISOR_META_AR_TOKEN in the environment.")
        }
        let payload = try auth.post(Self.url, fields: [
            ("access_token", appToken), ("frl_access_token", frla),
            ("logging_session_id", nextUUID().uuidString.lowercased()),
            ("device_id", nextUUID().uuidString.lowercased()),
            ("format", "json"), ("generate_session_cookies", "1"), ("generate_analytics_claim", "1"),
        ])
        if let message = errorMessage(payload) { throw LoginRefused("exchange refused: \(message)") }
        guard let value = payload["access_token"]?.contentOrNull, !value.isEmpty else {
            throw LoginRefused("no access_token in the response; keys: \(sortedKeys(payload))")
        }
        return Token(value)
    }
}

struct MetaAuthPost {
    private static let userAgent = "Dalvik/2.1.0 (Linux; U; Android 15) [FBAN/Stella;FBAV/289.0.0.25.162;FBSN/Android;FBSV/15;FBLC/en_US]"
    private let graph: MetaGraph

    init(http: any HttpPost) { graph = MetaGraph(http: http) }

    func post(_ url: String, fields: [(String, String)], authorization: String? = nil) throws -> KMap<KJson> {
        var headers = KMap<String>()
        if let authorization { headers["Authorization"] = authorization }
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        headers["User-Agent"] = Self.userAgent
        let reply = try graph.postForm(url: url, headers: headers, fields: fields)
        guard let json = (try? KJson.parse(kotlinDecodeToString(reply.body)))?.object else {
            throw TokenError("\(url): HTTP \(reply.status), not JSON")
        }
        return json
    }
}
