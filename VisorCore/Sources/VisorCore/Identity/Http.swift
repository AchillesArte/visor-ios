import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An HTTP response, including non-success statuses.
public struct HttpReply {
    public let status: Int
    public let body: [UInt8]

    public init(status: Int, body: [UInt8]) {
        self.status = status
        self.body = body
    }
}

public protocol HttpPost {
    func post(url: String, headers: KMap<String>, body: [UInt8]) throws -> HttpReply
}

/// Synchronous adapter for the Bloks and identity worker queues. Call off the UI thread.
public final class URLSessionHttpPost: HttpPost {
    public static let shared = URLSessionHttpPost()

    private let session: URLSession
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 30) {
        precondition(timeout.isFinite && timeout > 0)
        self.timeout = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = timeout
        session = URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    public func post(url: String, headers: KMap<String>, body: [UInt8]) throws -> HttpReply {
        try request("POST", url: url, headers: headers, body: body)
    }

    func request(_ method: String, url: String, headers: KMap<String>, body: [UInt8]) throws -> HttpReply {
        guard let address = URL(string: url), let scheme = address.scheme,
              ["http", "https"].contains(scheme.lowercased()), address.host != nil else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: address, timeoutInterval: timeout)
        request.httpMethod = method
        if method != "GET" { request.httpBody = Data(body) }
        for (name, value) in headers.entries { request.setValue(value, forHTTPHeaderField: name) }

        let pending = PendingReply()
        let task = session.dataTask(with: request) { data, response, error in
            pending.complete(Self.reply(data, response, error))
        }
        task.resume()
        return try pending.wait()
    }

    private static func reply(_ data: Data?, _ response: URLResponse?, _ error: Error?) -> Result<HttpReply, Error> {
        if let error { return .failure(error) }
        guard let response = response as? HTTPURLResponse else { return .failure(URLError(.badServerResponse)) }
        return .success(HttpReply(status: response.statusCode, body: data.map { Array($0) } ?? []))
    }

    private final class PendingReply: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var result: Result<HttpReply, Error> = .failure(URLError(.unknown))

        func complete(_ result: Result<HttpReply, Error>) {
            lock.withLock { self.result = result }
            done.signal()
        }

        func wait() throws -> HttpReply {
            done.wait()
            return try lock.withLock { try result.get() }
        }
    }

    private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // A redirect must not send account credentials or a form body to another origin.
            guard let from = response.url, let to = request.url,
                  from.scheme?.lowercased() == to.scheme?.lowercased(),
                  from.host?.lowercased() == to.host?.lowercased(),
                  effectivePort(from) == effectivePort(to) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        private func effectivePort(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
    }
}

/// Android gets these app credentials from BuildConfig. Windows reads the corresponding environment variables.
public struct MetaAppCredentials: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let hardware: String
    public let ar: String
    public let frl: String

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        hardware = environment["VISOR_META_HW_TOKEN"] ?? ""
        ar = environment["VISOR_META_AR_TOKEN"] ?? ""
        frl = environment["VISOR_META_FRL_TOKEN"] ?? ""
    }

    public var description: String { "MetaAppCredentials(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, unlabeledChildren: [] as [Any], displayStyle: .struct) }
}
