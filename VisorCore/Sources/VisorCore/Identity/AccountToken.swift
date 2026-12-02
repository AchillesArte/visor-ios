import Foundation

/// The account returned by the exchange. Keep the token and account fields out of diagnostics.
public struct AccountIdentity: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let accessToken: String
    public let userId: String
    public let appId: String
    public let accountId: String
    public let name: String
    public let profilePictureUrl: String
    public let isEmployee: Bool
    public let isTestUser: Bool
    public let analyticsClaim: String

    public var description: String { "AccountIdentity(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct AccountTokenExchange {
    private static let appID = "1463123261063354"
    private let auth: MetaAuthPost

    public init(http: any HttpPost = URLSessionHttpPost.shared) {
        auth = MetaAuthPost(http: http)
    }

    public func exchange(_ userToken: Token) throws -> AccountIdentity {
        let payload = try auth.post("https://ar.graph.meta.com/app_token_exchange", fields: [
            ("target_app_id", Self.appID),
            ("package_name", "com.meta.smartglass.app.accounts"),
            ("extras", "account_id,is_employee,is_test_user,name,profile_picture_url,analytics_claim"),
        ], authorization: "OAuth \(userToken.value)")
        try checkSession(payload)
        if let message = errorMessage(payload) { throw TokenError("token exchange refused: \(message)") }

        func text(_ key: String) -> String? { payload[key]?.contentOrNull }
        guard let accessToken = text("access_token"), !accessToken.isEmpty,
              let userId = text("user_id"), !userId.isEmpty else {
            throw TokenError("no access_token or user_id in the answer; keys: \(sortedKeys(payload))")
        }
        return AccountIdentity(
            accessToken: accessToken,
            userId: userId,
            appId: text("app_id") ?? Self.appID,
            accountId: text("account_id") ?? "",
            name: text("name") ?? "",
            profilePictureUrl: text("profile_picture_url") ?? "",
            isEmployee: text("is_employee").flatMap(kotlinxBoolean) == true,
            isTestUser: text("is_test_user").flatMap(kotlinxBoolean) == true,
            analyticsClaim: text("analytics_claim") ?? ""
        )
    }
}
