import Foundation
import Dispatch

/// The adapter checks HTTP status, streams a single GET in order, and closes the GET on cancel.
/// It supplies credentials per destination and checks the response to each POST.
protocol LegacySSEIO: AnyObject {
    func start(_ url: URL, accept: String,
               receive: @escaping (LegacySSEInput) -> Void) throws
    func post(_ url: URL, body: Data, contentType: String) throws
    func cancel()
}

enum LegacySSEInput {
    case contentType(String?)
    case bytes(Data)
    case end
    case failure(McpSessionError)
}

/// A single consumer can wait before or after the stream publishes a result.
private final class LegacySSEAnswer<T> {
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Result<T, Error>?

    func complete(_ result: Result<T, Error>) {
        lock.withLock {
            if value == nil {
                value = result
                ready.signal()
            }
        }
    }

    func get(by deadline: DispatchTime) throws -> T {
        guard ready.wait(timeout: deadline) == .success else { throw McpDeadline() }
        return try lock.withLock { try value!.get() }
    }
}

final class LegacySSE: McpSessionLink {
    let kind = McpLinkKind.sse
    private let base: URL
    private let io: LegacySSEIO
    private let inbound: (KJson) -> KJson?
    private let condition = NSLock()
    private let handler = DispatchQueue(label: "visor.mcp.legacy.inbound")
    private let opening = LegacySSEAnswer<URL>()
    private var parser = AssistantEventStream()
    private var endpoint: URL?
    private var pending: [String: LegacySSEAnswer<KJson>] = [:]
    private var ended: McpSessionError?
    private var version: String?
    private var cancelled = false
    var alive: Bool { condition.withLock { ended == nil } }
    var protocolVersion: String? {
        get { condition.withLock { version } }
        set { condition.withLock { version = newValue } }
    }

    init(url: URL, io: LegacySSEIO, inbound: @escaping (KJson) -> KJson?) {
        base = url
        self.io = io
        self.inbound = inbound
    }

    func open(timeoutMs: Int = 10_000) throws {
        let deadline = DispatchTime.now() + .milliseconds(max(0, timeoutMs))
        do {
            try io.start(base, accept: "text/event-stream") { [weak self] input in self?.receive(input) }
            _ = try opening.get(by: deadline)
        } catch is McpDeadline {
            close()
            throw McpSessionError(kind: .notMcp, message: "the event stream never said where to send messages")
        } catch {
            close()
            throw error
        }
    }

    func request(_ message: KJson, deadlineMs: Int64) throws -> KJson {
        guard let id = message["id"]?.contentOrNull else {
            throw McpSessionError(kind: .protocolError, message: "missing request ID")
        }
        let deadline = DispatchTime.now() + .milliseconds(Int(clamping: max(0, deadlineMs)))
        let answer = LegacySSEAnswer<KJson>()
        try condition.withLock {
            if let ended { throw ended }
            pending[id] = answer
        }
        defer { _ = condition.withLock { pending.removeValue(forKey: id) } }
        try send(message)
        return try answer.get(by: deadline)
    }

    func send(_ message: KJson) throws {
        let url = try condition.withLock {
            guard let endpoint else { throw McpSessionError(kind: .protocolError, message: "not open") }
            return endpoint
        }
        try io.post(url, body: Data(mcpJsonText(message).utf8), contentType: "application/json; charset=utf-8")
    }

    func close() {
        finish(Self.eof)
        let stop = condition.withLock { () -> Bool in
            defer { cancelled = true }
            return !cancelled
        }
        if stop { io.cancel() }
    }

    private static var eof: McpSessionError {
        McpSessionError(kind: .unreachable, message: "the server closed its event stream")
    }

    private func finish(_ error: McpSessionError) {
        condition.withLock {
            guard ended == nil else { return }
            ended = error
            opening.complete(.failure(error))
            for reply in pending.values { reply.complete(.failure(error)) }
            pending.removeAll()
        }
    }

    private func receive(_ input: LegacySSEInput) {
        guard alive else { return }
        switch input {
        case .contentType(let mime):
            let type = mime?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
            if type != "text/event-stream" {
                finish(McpSessionError(kind: .notMcp, message: "the server answered with \(type ?? "nothing"), not an event stream"))
            }
        case .failure(let error): finish(error)
        case .bytes(let data): parser.feed(data) { event, text in process(event, text); return alive }
        case .end:
            parser.finish { event, text in process(event, text); return alive }
            finish(Self.eof)
        }
    }

    private func resolve(_ text: String) -> URL? {
        let reference = kotlinTrim(text)
        if reference.isEmpty { return base }
        guard let url = URL(string: reference, relativeTo: base),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        return parts.url
    }

    private func process(_ event: String, _ text: String) {
        if event == "endpoint" {
            guard let url = resolve(text) else { return }
            condition.withLock {
                guard ended == nil, endpoint == nil else { return }
                endpoint = url
                opening.complete(.success(url))
            }
            return
        }
        let messages = mcpParsedMessages(text)
        for item in messages {
            if item["method"] != nil {
                handler.async { [weak self] in
                    guard let self, !self.condition.withLock({ self.cancelled }),
                          let response = self.inbound(item) else { return }
                    try? self.send(response)
                }
            } else if let id = item["id"]?.content {
                condition.withLock { pending.removeValue(forKey: id)?.complete(.success(item)) }
            }
        }
    }
}
