public enum LinkedAccountType: Int, CaseIterable {
    case facebook = 1
    case instagram = 2
    case threads = 3

    public var graphName: String {
        switch self {
        case .facebook: return "FACEBOOK"
        case .instagram: return "INSTAGRAM"
        case .threads: return "THREADS"
        }
    }

    public var appID: String {
        switch self {
        case .facebook: return "1053491986377452"
        case .instagram: return "1313693057438013"
        case .threads: return "1590413528774085"
        }
    }
}

public struct LinkedAccountRef: Equatable {
    public let type: LinkedAccountType
    public let obfuscatedID: String
    public let name: String
    public let forGlasses: Bool

    public init(type: LinkedAccountType, obfuscatedID: String, name: String, forGlasses: Bool) {
        self.type = type
        self.obfuscatedID = obfuscatedID
        self.name = name
        self.forGlasses = forGlasses
    }
}

public struct LinkedTokens: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let accessToken: String
    public let firstPartyToken: String?

    public init(accessToken: String, firstPartyToken: String?) {
        self.accessToken = accessToken
        self.firstPartyToken = firstPartyToken
    }

    public var description: String { "LinkedTokens(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, unlabeledChildren: [] as [Any], displayStyle: .struct) }
}

extension MetaGraph {
    public func fetchLinkedAccounts(accessToken: String) throws -> [LinkedAccountRef] {
        let json = try post(Token(accessToken), "MetaLinkedAccounts", "3214186391731893797068997674",
                            networkObject([]), locale: nil)
        var seen = Set<LinkedAccountType>()
        return (json["data"]?["wearable_linked_accounts"]?.array ?? []).compactMap { node in
            guard let id = node.networkText("obfuscated_id"),
                  let name = node.networkText("account_type")?.uppercased(),
                  let type = LinkedAccountType.allCases.first(where: { $0.graphName == name }),
                  seen.insert(type).inserted else { return nil }
            return LinkedAccountRef(type: type, obfuscatedID: id, name: node.networkText("display_name") ?? "",
                                    forGlasses: node["is_enabled_for_wearable"]?.content == "true")
        }
    }

    public func fetchLinkedTokens(accountsToken: String, account: LinkedAccountRef, deviceID: String) throws -> LinkedTokens? {
        let variables = networkStrings([
            ("obfuscated_account_id", account.obfuscatedID), ("account_type", account.type.graphName),
            ("app_id", account.type.appID), ("package_name", "com.facebook.stella"),
            ("device_id", deviceID), ("service", "WEARABLES_LINKED_ACCOUNTS"),
        ])
        let json = try post(Token(accountsToken), "MetaLinkedAccountAccessAndFirstPartyTokensQuery",
                            "254156320718283261599350148705", variables, locale: nil)
        let node = json.networkPath("data", "fx_ar_linked_access_and_first_party_token_from_obid")
        guard let token = node?.networkNonBlank("token") else { return nil }
        return LinkedTokens(accessToken: token, firstPartyToken: node?.networkNonBlank("first_party_token"))
    }

    public func fetchLinkedMetadata(type: LinkedAccountType, tokens: LinkedTokens) throws -> String? {
        let fields: [(String, String)]?
        switch type {
        case .facebook: fields = try facebookMetadata(tokens.accessToken)
        case .instagram:
            guard let token = tokens.firstPartyToken else { return nil }
            fields = try instagramMetadata(token)
        case .threads: fields = try threadsMetadata(tokens.accessToken)
        }
        return fields.map { kotlinxToString(networkStrings($0)) }
    }

    private func facebookMetadata(_ accessToken: String) throws -> [(String, String)]? {
        let json = try metadataPost("OAuth \(accessToken)", "FacebookAccountQuery", "28485218910396071647441165961",
                                    url: "https://graph.facebook.com/graphql")
        guard let actor = json.networkPath("data", "viewer", "actor"), let id = actor.networkNonBlank("id") else { return nil }
        return [("user_id", id), ("name", actor.networkText("name") ?? "")]
    }

    private func instagramMetadata(_ session: String) throws -> [(String, String)]? {
        let json = try metadataPost(session, "InstagramAccountQuery", "202856306910776971470899218030",
                                    url: "https://i.instagram.com/graphql_www")
        guard let viewer = json.networkPath("data", "ig_viewer"), let id = viewer.networkNonBlank("id"),
              let messaging = viewer.networkNonBlank("messaging_user_id") else { return nil }
        return [("user_id", id), ("username", viewer.networkText("username") ?? ""), ("messaging_user_id", messaging)]
    }

    private func threadsMetadata(_ accessToken: String) throws -> [(String, String)]? {
        let json = try metadataPost(accessToken, "ThreadsAccountQuery", "131157504210866109592346958212",
                                    url: "https://i.instagram.com/graphql_www")
        guard let viewer = json.networkPath("data", "wearables_display_th_viewer"),
              let id = viewer.networkNonBlank("id") else { return nil }
        return [("user_id", id), ("username", viewer.networkText("username") ?? "")].filter { !$0.1.isEmpty }
    }

    private func metadataPost(_ authorization: String, _ name: String, _ docID: String, url: String) throws -> KJson {
        let (_, json) = try post(authorization: authorization, friendlyName: name, docID: docID,
                                 variables: "{}", url: url, locale: nil)
        return .object(json)
    }
}
