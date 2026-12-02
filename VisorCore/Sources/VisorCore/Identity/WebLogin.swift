import Foundation

public struct AuthorizeRequest {
    public let url: URL
    public let redirectURI: URL
    let state: String
}

/// A host that can return the final authorization redirect for this request.
public protocol LoginBrowser {
    func authorize(_ request: AuthorizeRequest) async throws -> URL
}

/// Stores the sealed FRLA and shares a single exchanged token per login source.
public final class WebLoginSource {
    private static let appID = "934401142814369"
    private static let redirectURI = URL(string: "https://accounts.meta.com/native/oidc/redirect/metaai")!
    private static let authorizeURL = "https://accounts.meta.com/oidc/"
    private static let exchangeURL = "https://api.accounts.meta.com/native/oidc/token-exchange/"

    private let cacheFile: URL
    private let sealer: any IdentitySealer
    private let auth: MetaAuthPost
    private let login: FrlaLogin
    private let randomBytes: (Int) -> [UInt8]
    private let lock = NSLock()
    private var loggedIn: Bool?
    private var token: Token?
    private var browserAttempt: UUID?

    public convenience init(cacheFile: URL, sealer: any IdentitySealer,
                            http: any HttpPost = URLSessionHttpPost.shared,
                            credentials: MetaAppCredentials = .init()) {
        self.init(cacheFile: cacheFile, sealer: sealer, http: http,
                  credentials: credentials, randomBytes: secureRandomBytes)
    }

    init(cacheFile: URL, sealer: any IdentitySealer, http: any HttpPost,
         credentials: MetaAppCredentials, randomBytes: @escaping (Int) -> [UInt8]) {
        self.cacheFile = cacheFile
        self.sealer = sealer
        self.auth = MetaAuthPost(http: http)
        self.login = FrlaLogin(http: http, credentials: credentials)
        self.randomBytes = randomBytes
    }

    public var hasCachedLogin: Bool {
        lock.withLock {
            if let loggedIn { return loggedIn }
            let present = readCache() != nil
            loggedIn = present
            return present
        }
    }

    public func get() throws -> Token {
        try lock.withLock {
            if let token { return token }
            guard let cached = readCache() else { throw TokenError("not logged in to Meta") }
            do {
                let fresh = try login.exchangeFrla(cached)
                token = fresh
                return fresh
            } catch let error as LoginRefused {
                throw TokenError("the saved Meta login no longer works (\(error.message)); log in again")
            }
        }
    }

    public func forget(_ dropped: Token) {
        lock.withLock {
            if token?.instance === dropped.instance { token = nil }
        }
    }

    public func begin() -> AuthorizeRequest {
        let state = Data(randomBytes(16)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let query = pyUrlencode([
            ("app_id", Self.appID), ("scope", "openid"), ("response_type", "code"),
            ("redirect_uri", Self.redirectURI.absoluteString), ("state", state),
        ])
        return AuthorizeRequest(url: URL(string: "\(Self.authorizeURL)?\(query)")!,
                                redirectURI: Self.redirectURI, state: state)
    }

    public func signIn(using browser: any LoginBrowser) async throws {
        let attempt = UUID()
        lock.withLock { browserAttempt = attempt }
        defer {
            lock.withLock { if browserAttempt == attempt { browserAttempt = nil } }
        }
        let request = begin()
        let redirect = try await browser.authorize(request)
        let code = try request.authorizationCode(from: redirect)
        try lock.withLock {
            try Task.checkCancellation()
            guard browserAttempt == attempt else { throw CancellationError() }
            try writeCache(exchangeCode(code))
        }
    }

    public func finishCode(_ code: String) throws {
        try lock.withLock { try writeCache(exchangeCode(code)) }
    }

    public func finishToken(_ frla: String) throws {
        try lock.withLock { try writeCache(frla) }
    }

    /// Consume the result from the same native Bloks flow used by Android.
    public func finishNative(_ outcome: Bloks.BloksSession.Outcome) throws {
        switch outcome {
        case .code(let code): try finishCode(code)
        case .token(let frla): try finishToken(frla)
        case .failed(let reason): throw TokenError(reason)
        case .cancelled: return
        }
    }

    public func logOut() {
        lock.withLock {
            browserAttempt = nil
            token = nil
            try? FileManager.default.removeItem(at: cacheFile)
            loggedIn = false
        }
    }

    private func readCache() -> String? {
        guard let data = try? Data(contentsOf: cacheFile),
              let plain = try? sealer.unseal(Array(data)) else { return nil }
        let text = kotlinTrim(kotlinDecodeToString(plain))
        return text.isEmpty ? nil : text
    }

    private func writeCache(_ frla: String) throws {
        let blob = try sealer.seal(Array(frla.utf8))
        try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(blob).write(to: cacheFile, options: .atomic)
        browserAttempt = nil
        token = nil
        loggedIn = true
    }

    private func exchangeCode(_ code: String) throws -> String {
        let payload = try auth.post(Self.exchangeURL, fields: [
            ("mt_app_id", Self.appID), ("oidc_auth_code", code), ("redirect_uri", Self.redirectURI.absoluteString),
        ])
        if let token = payload["access_token"]?.contentOrNull, !token.isEmpty,
           let userId = payload["user_id"]?.contentOrNull, !userId.isEmpty { return token }

        let problem = ["title", "status", "detail"].compactMap { key in
            payload[key]?.contentOrNull.map { "\(key)=\($0)" }
        }
        if !problem.isEmpty { throw TokenError("token-exchange refused the code: \(problem.joined(separator: ", "))") }
        throw TokenError("token-exchange returned no access_token/user_id pair; keys: \(sortedKeys(payload))")
    }
}

extension AuthorizeRequest {
    func authorizationCode(from redirect: URL) throws -> String {
        guard var received = URLComponents(url: redirect, resolvingAgainstBaseURL: false),
              received.fragment == nil else { throw TokenError("Unexpected login redirect") }
        let items = received.queryItems ?? []
        received.query = nil
        guard received.url?.absoluteString == redirectURI.absoluteString else {
            throw TokenError("Unexpected login redirect")
        }
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, states[0].value == state else { throw TokenError("Invalid login state") }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes[0].value, !code.isEmpty,
              !items.contains(where: { $0.name == "error" }) else {
            throw TokenError("Login redirect did not contain an authorization code")
        }
        return code
    }
}
