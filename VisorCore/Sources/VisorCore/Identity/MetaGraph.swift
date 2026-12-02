import Foundation

/// Meta's account and wearable Graph endpoints share one form transport.
public struct MetaGraph {
    public static let endpoint = "https://ar-genai.graph.meta.com/graphql"
    private let http: any HttpPost

    public init(http: any HttpPost = URLSessionHttpPost.shared) { self.http = http }

    func post(authorization: String, friendlyName: String, docID: String, variables: String,
              url: String = Self.endpoint, locale: String? = "en_US") throws -> (Int, KMap<KJson>) {
        var fields = [
            ("fb_api_req_friendly_name", friendlyName), ("client_doc_id", docID),
            ("variables", variables), ("method", "post"),
        ]
        if let locale { fields.append(("locale", locale)) }
        fields += [("pretty", "false"), ("format", "json")]
        let headers = KMap([("Authorization", authorization), ("Content-Type", "application/x-www-form-urlencoded")])
        let reply = try postForm(url: url, headers: headers, fields: fields)
        guard let json = (try? KJson.parse(kotlinDecodeToString(reply.body)))?.object else {
            throw TokenError("Meta answered \(reply.status) with no JSON")
        }
        try checkSession(json)
        if let errors = json["errors"] {
            let excerpt = String(decoding: kotlinxToString(errors).utf16.prefix(200), as: UTF16.self)
            throw TokenError("Meta refused: \(excerpt)")
        }
        return (reply.status, json)
    }

    func post(_ token: Token, _ name: String, _ docID: String, _ variables: KJson,
              locale: String? = "en_US") throws -> KJson {
        let (_, json) = try post(authorization: "OAuth \(token.value)", friendlyName: name, docID: docID,
                                 variables: kotlinxToString(variables), locale: locale)
        return .object(json)
    }

    public func constellationPost(token: Token, friendlyName: String, docID: String,
                                  info: KMap<KJson>) throws -> (Int, KMap<KJson>) {
        let variables = networkObject([("fetch_request", networkObject([
            ("constellation_updates_request_info", .array([.object(info)])),
        ]))])
        return try post(authorization: "OAuth \(token.value)", friendlyName: friendlyName, docID: docID,
                        variables: kotlinxToString(variables))
    }

    func postForm(url: String, headers: KMap<String>, fields: [(String, String)]) throws -> HttpReply {
        do {
            return try http.post(url: url, headers: headers, body: Array(pyUrlencode(fields).utf8))
        } catch {
            throw TokenError("Meta could not be reached: \(error.localizedDescription)", unreachable: true)
        }
    }
}

func networkObject(_ pairs: [(String, KJson)]) -> KJson { .object(KMap(pairs)) }
func networkStrings(_ pairs: [(String, String)]) -> KJson {
    networkObject(pairs.map { ($0.0, .string($0.1)) })
}

extension KJson {
    func networkText(_ key: String) -> String? { self[key]?.contentOrNull }
    func networkNumber(_ key: String) -> Int64? { networkText(key).flatMap(kotlinxLong) }

    func networkNonBlank(_ key: String) -> String? {
        guard let text = networkText(key), !kotlinIsBlank(text) else { return nil }
        return text
    }

    func networkPath(_ keys: String...) -> KJson? {
        keys.reduce(self as KJson?) { value, key in
            guard let next = value?[key], next.object != nil else { return nil }
            return next
        }
    }
}
