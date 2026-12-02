import Foundation

/// One Visor registration. The console and the glasses host can pass respond to BrainSession.
public final class ChatGptPlan: @unchecked Sendable {
    public static let api = "https://api.openai.com/v1"
    static let issuer = "https://auth.openai.com"
    static let useScope = "chatgpt.tokens.use.direct"
    static let callbackPath = "/auth/callback"
    static let dynamicClient = "dynamic_agent_client"
    static let refusedGrants: Set<String> = ["invalid_grant", "refresh_token_reused", "refresh_token_expired", "refresh_token_invalidated"]

    public struct PlanError: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Profile: Codable {
        var host = "urn:uuid:" + UUID().uuidString.lowercased()
        var client: String?
        var subject: String?
        var label: String?
        var tokens: Tokens?
    }

    struct Tokens: Codable {
        let access: String
        let refresh: String?
        let expiration: Date

        init(_ response: KJson, now: Date, previousRefresh: String? = nil) throws {
            guard let access = response["access_token"]?.contentOrNull, !access.isEmpty else {
                throw PlanError("ChatGPT returned no access token.")
            }
            let duration = Double(response["expires_in"]?.content ?? "") ?? 3600
            guard duration.isFinite, duration > 0 else {
                throw PlanError("ChatGPT returned an invalid token lifetime.")
            }
            self.access = access
            let replacement = response["refresh_token"]?.contentOrNull ?? ""
            refresh = replacement.isEmpty ? previousRefresh : replacement
            expiration = now.addingTimeInterval(duration)
        }
    }

    struct Attempt {
        let redirect: String
        let state: String
        let nonce: String
        let verifier: String
        let client: String?
        let deadline: Date

        func page(host: String, label: String?) -> URL {
            var components = URLComponents(string: ChatGptPlan.issuer + "/api/accounts/authorize")!
            var fields = [
                ("client_id", client ?? ChatGptPlan.dynamicClient), ("ext_agent_host_id", host),
                ("response_type", "code"), ("redirect_uri", redirect), ("resource", ChatGptPlan.api),
                ("scope", "openid profile email offline_access resource.invoke " + ChatGptPlan.useScope),
                ("state", state), ("nonce", nonce), ("code_challenge", ChatGptPlan.challenge(verifier)),
                ("code_challenge_method", "S256")
            ]
            if client == nil { fields.append(("agent_name_hint", "Visor")) }
            if let label, label.contains("@") { fields.append(("login_hint", label)) }
            components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
            return components.url!
        }

        func callback(_ target: String) throws -> (client: String, code: String) {
            guard let parts = URLComponents(string: target), parts.scheme == nil, parts.host == nil,
                  parts.fragment == nil, parts.path == ChatGptPlan.callbackPath else {
                throw PlanError("Unexpected ChatGPT callback.")
            }
            let query = parts.queryItems ?? []
            func one(_ name: String) -> String? {
                let items = query.filter { $0.name == name }
                return items.count == 1 ? items.first?.value : nil
            }
            guard one("state") == state else { throw PlanError("The callback belongs to another sign-in.") }
            if one("error") != nil { throw PlanError("ChatGPT sign-in was declined or cancelled.") }
            let issued = one("client_id")
            guard let resolved = client ?? issued, !resolved.isEmpty, resolved != ChatGptPlan.dynamicClient,
                  issued == nil || issued == resolved,
                  let code = one("code"), !code.isEmpty else { throw PlanError("Incomplete ChatGPT callback.") }
            return (resolved, code)
        }
    }

    typealias HTTP = (_ method: String, _ url: String, _ headers: KMap<String>, _ body: [UInt8]) throws -> HttpReply
    typealias IdentityCheck = (_ jwt: String, _ client: String, _ nonce: String, _ now: Date) throws -> KJson
    private let lock = NSLock()
    private let accountLock = NSLock()
    private let network = DispatchQueue(label: "Visor.ChatGPT", qos: .utility)
    private let http: HTTP
    private let identity: IdentityCheck
    private let clock: () -> Date
    private let save: (Profile) throws -> Void
    private var profile: Profile
    private var attempt: Attempt?
    private var accountLabel: String?

    public var account: String? { accountLock.withLock { accountLabel } }

    public init(file: URL, sealer: any IdentitySealer) throws {
        let http = URLSessionHttpPost(timeout: 45)
        self.http = http.request
        self.identity = { try ChatGptIdentity.check($0, client: $1, nonce: $2, now: $3, http: http.request) }
        self.clock = Date.init
        if FileManager.default.fileExists(atPath: file.path) {
            profile = try JSONDecoder().decode(Profile.self, from: Data(sealer.unseal(Array(Data(contentsOf: file)))))
        } else {
            profile = Profile()
        }
        accountLabel = profile.tokens == nil ? nil : profile.label
        save = { profile in
            let plain = try JSONEncoder().encode(profile)
            let sealed = try sealer.seal(Array(plain))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(sealed).write(to: file, options: .atomic)
        }
    }

    init(profile: Profile = Profile(), clock: @escaping () -> Date, http: @escaping HTTP,
         identity: @escaping IdentityCheck, save: @escaping (Profile) throws -> Void = { _ in }) {
        self.profile = profile
        self.accountLabel = profile.tokens == nil ? nil : profile.label
        self.clock = clock
        self.http = http
        self.identity = identity
        self.save = save
    }

    public func begin(port: UInt16) throws -> URL {
        try lock.withLock {
            guard port > 0 else { throw PlanError("ChatGPT needs a bound callback port.") }
            try save(profile)
            let pending = Attempt(redirect: "http://127.0.0.1:\(port)" + Self.callbackPath, state: Self.secret(32),
                                  nonce: Self.secret(32), verifier: Self.secret(64), client: profile.client,
                                  deadline: clock().addingTimeInterval(600))
            attempt = pending
            return pending.page(host: profile.host, label: profile.label)
        }
    }

    public func cancel() { lock.withLock { attempt = nil } }

    public func finish(callback: String) throws {
        try lock.withLock {
            guard let pending = attempt, clock() < pending.deadline else { throw PlanError("ChatGPT sign-in timed out.") }
            let authorization = try pending.callback(callback)
            attempt = nil
            do {
                let response = try tokenForm([
                    ("grant_type", "authorization_code"), ("client_id", authorization.client),
                    ("code", authorization.code), ("code_verifier", pending.verifier), ("redirect_uri", pending.redirect)
                ])
                try storeAuthorized(response, client: authorization.client, nonce: pending.nonce)
            } catch is RefusedGrant {
                if profile.client == nil {
                    var next = profile
                    next.client = authorization.client
                    try commit(next)
                }
                throw PlanError("ChatGPT refused the code. Select Continue with ChatGPT to try again.")
            }
        }
    }

    private func storeAuthorized(_ response: KJson, client: String, nonce: String) throws {
        guard let jwt = response["id_token"]?.contentOrNull else { throw PlanError("ChatGPT returned no identity token.") }
        let claims = try identity(jwt, client, nonce, clock())
        guard let subject = claims["sub"]?.contentOrNull, !subject.isEmpty,
              profile.subject == nil || profile.subject == subject else {
            throw PlanError("ChatGPT returned a different account for this registration.")
        }
        var next = profile
        next.client = client
        next.subject = subject
        next.label = claims["email"]?.contentOrNull ?? claims["name"]?.contentOrNull ?? "ChatGPT"
        let granted = (response["scope"]?.contentOrNull ?? "").split { $0 == " " || $0 == "+" }
        guard granted.contains(Substring(Self.useScope)) else {
            next.tokens = nil
            try commit(next)
            throw PlanError("ChatGPT did not grant Visor access to your plan.")
        }
        next.tokens = try Tokens(response, now: clock())
        try commit(next)
    }

    public func signOut() throws {
        try lock.withLock {
            attempt = nil
            try clearSession()
        }
    }

    public struct Model {
        public let id: String
        public let name: String
    }

    public func models() throws -> [Model] {
        try lock.withLock {
            let reply = try authenticated("GET", path: "/models")
            guard (200..<300).contains(reply.status) else { throw Self.modelError(reply.status, Self.json(reply.body)) }
            let rows = Self.json(reply.body)?["models"]?.array ?? []
            return rows.compactMap { row in
                guard row["visibility"]?.content == "list", let id = row["slug"]?.contentOrNull, !id.isEmpty else { return nil }
                let name = row["display_name"]?.contentOrNull ?? ""
                return Model(id: id, name: name.isEmpty ? id : name)
            }
        }
    }

    public func respond(_ body: KJson) async throws -> KJson {
        try await offload { try self.respondBlocking(body) }
    }

    public func availableModels() async throws -> [Model] {
        try await offload { try self.models() }
    }

    private func offload<T>(_ request: @escaping @Sendable () throws -> T) async throws -> T {
        let reply = Deferred<T>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            network.async {
                guard !reply.isCompleted else { return }
                do { reply.complete(try request()) }
                catch { reply.completeExceptionally(error) }
            }
            return try await reply.await()
        } onCancel: {
            reply.completeExceptionally(CancellationError())
        }
    }

    private func respondBlocking(_ body: KJson) throws -> KJson {
        try lock.withLock {
            guard var object = body.object else { throw PlanError("Invalid Responses request.") }
            object["stream"] = .literal("true")
            object["store"] = .literal("false")
            let reply = try authenticated("POST", path: "/responses", body: Array(pyJsonDumps(.object(object)).utf8))
            guard (200..<300).contains(reply.status) else { throw Self.modelError(reply.status, Self.json(reply.body)) }
            return try Self.stream(reply.body)
        }
    }

    private func authenticated(_ method: String, path: String, body: [UInt8] = []) throws -> HttpReply {
        guard let tokens = profile.tokens else { throw PlanError("Sign in to ChatGPT first.") }
        let access = clock() < tokens.expiration.addingTimeInterval(-120) ? tokens.access : try renew()
        func request(_ token: String) throws -> HttpReply {
            let accept = method == "GET" ? "application/json" : "text/event-stream"
            return try http(method, Self.api + path, KMap([
                ("Authorization", "Bearer " + token), ("Accept", accept), ("Content-Type", "application/json")
            ]), body)
        }
        let reply = try request(access)
        guard reply.status == 401 else { return reply }
        return try request(renew())
    }

    private func renew() throws -> String {
        guard let client = profile.client, let refresh = profile.tokens?.refresh else { try expire() }
        do {
            let response = try tokenForm([("grant_type", "refresh_token"), ("client_id", client), ("refresh_token", refresh)])
            var next = profile
            let tokens = try Tokens(response, now: clock(), previousRefresh: refresh)
            next.tokens = tokens
            try commit(next)
            return tokens.access
        } catch is RefusedGrant {
            try expire()
        }
    }

    private func expire() throws -> Never {
        try clearSession()
        throw PlanError("The ChatGPT sign-in expired. Sign in again.")
    }

    private func clearSession() throws {
        var next = profile
        next.tokens = nil
        try commit(next)
    }

    private func commit(_ next: Profile) throws {
        try save(next)
        profile = next
        accountLock.withLock { accountLabel = next.tokens == nil ? nil : next.label }
    }

    private struct RefusedGrant: Error {}

    private func tokenForm(_ fields: [(String, String)]) throws -> KJson {
        let all = fields + [("resource", Self.api)]
        let body = all.map { Self.formComponent($0.0) + "=" + Self.formComponent($0.1) }.joined(separator: "&")
        let reply = try http("POST", Self.issuer + "/api/accounts/oauth/token",
                             KMap([("Content-Type", "application/x-www-form-urlencoded"), ("Accept", "application/json")]),
                             Array(body.utf8))
        let parsed = Self.json(reply.body)
        guard (200..<300).contains(reply.status), let parsed, parsed.object != nil else {
            if let error = parsed?["error"]?.contentOrNull, Self.refusedGrants.contains(error) { throw RefusedGrant() }
            throw PlanError("ChatGPT token exchange failed (HTTP \(reply.status)).")
        }
        return parsed
    }

    static func formComponent(_ value: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: safe)!
    }

    static func challenge(_ verifier: String) -> String { base64url(Data(SHA256.hash(Array(verifier.utf8)))) }

    private static func secret(_ count: Int) -> String {
        var random = SystemRandomNumberGenerator()
        return base64url(Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) }))
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode64(_ text: String) -> Data? {
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        return Data(base64Encoded: standard)
    }

    static func json(_ bytes: [UInt8]) -> KJson? { try? KJson.parse(String(decoding: bytes, as: UTF8.self)) }

    private static func modelError(_ status: Int, _ body: KJson?) -> AssistantBrain.Failure {
        let error = body?["error"] ?? body
        switch error?["code"]?.content {
        case "subscription_sharing_usage_limit_exceeded": return .init("ChatGPT plan usage limit reached.")
        case "subscription_sharing_user_not_eligible": return .init("ChatGPT does not share this account’s plan with Visor. Check ChatGPT usage settings.")
        default:
            let message = (error?["message"]?.contentOrNull ?? "").lowercased()
            let hints = ["reasoning", "encrypted", "include", "namespace", "thinking"].filter { message.contains($0) }
            let code = error?["code"]?.content == "subscription_sharing_unsupported_capability" ? 400 : status
            return .init("the model answered \(code): " + (hints.isEmpty ? "request failed" : hints.joined(separator: ", ")))
        }
    }

    static func stream(_ bytes: [UInt8]) throws -> KJson {
        var items: [KJson] = []
        var deltas = ""
        for line in String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            guard let event = try? KJson.parse(String(line.dropFirst(5))) else { continue }
            switch event["type"]?.content {
            case "response.output_item.done":
                if let item = event["item"], item.object != nil { items.append(item) }
            case "response.output_text.delta": deltas += event["delta"]?.contentOrNull ?? ""
            case "response.completed", "response.incomplete":
                return try finalResponse(event["response"], items: items, deltas: deltas)
            case "response.failed": throw modelError(502, event["response"])
            case "error": throw modelError(502, event)
            default: continue
            }
        }
        throw PlanError("The ChatGPT stream ended before a final response.")
    }

    private static func finalResponse(_ response: KJson?, items: [KJson], deltas: String) throws -> KJson {
        guard var final = response?.object else { throw PlanError("ChatGPT returned an invalid response.") }
        if final["output"]?.array?.isEmpty == false { return .object(final) }
        if items.isEmpty, !deltas.isEmpty {
            let text = KJson.object(KMap([("type", .string("output_text")), ("text", .string(deltas))]))
            let message = KJson.object(KMap([("type", .string("message")), ("role", .string("assistant")), ("content", .array([text]))]))
            final["output"] = .array([message])
        } else {
            final["output"] = .array(items)
        }
        return .object(final)
    }
}
