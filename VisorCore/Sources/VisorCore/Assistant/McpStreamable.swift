import Foundation

struct McpHttpReply {
    let code: Int
    let headers: [String: String]
    let body: Data
    /// An adapter may stream an open-ended SSE body, stopping when the consumer returns false.
    var readChunks: (((Data) -> Bool) throws -> Void)? = nil

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func requireSuccess(session: Bool) throws {
        guard !(200..<300).contains(code) else { return }
        let prefix = String(decoding: body.prefix(4096), as: UTF8.self)
        let trimmed = kotlinTrim(prefix)
        let object = trimmed.hasPrefix("[") ? nil : mcpParsedMessages(trimmed).first
        func string(_ value: KJson?) -> String {
            guard let value else { return "" }
            return value.content ?? mcpJsonText(value)
        }
        let error = object?["error"]
        var said: String
        if error?.object != nil {
            said = string(error?["message"])
        } else {
            said = string(object?["error_description"])
            if said.isEmpty { said = string(error) }
        }
        if kotlinTrim(said).isEmpty {
            said = String(decoding: prefix.utf16.prefix(160), as: UTF16.self)
            if kotlinTrim(said).isEmpty || kotlinTrim(said).hasPrefix("<") { said = "" }
        }
        let kind: McpSessionError.Kind
        switch code {
        case 401: kind = .unauthorized
        case 403: kind = .forbidden
        case 404: kind = session ? .sessionGone : .notMcp
        case 405, 406, 415: kind = .notMcp
        case 408, 504: kind = .timeout
        default: kind = .protocolError
        }
        throw McpSessionError(kind: kind, message: "HTTP \(code)" + (said.isEmpty ? "" : ": " + said),
                              challenge: code == 401 ? header("WWW-Authenticate") : nil)
    }
}

/// The executor supplies HTTP responses and owns I/O and deadline enforcement.
final class McpStreamable: McpSessionLink {
    typealias Exchange = (String, [String: String], Data?, Int64?) throws -> McpHttpReply
    let kind = McpLinkKind.streamable
    private let lock = NSLock()
    private var closed = false
    private var version: String?
    private var session: String?
    private var lastHeaders: [String: String] = [:]
    private let headers: () throws -> [String: String]
    private let exchange: Exchange
    private let endSession: (@escaping () -> Void) -> Void
    private let inbound: (KJson) -> KJson?

    init(headers: @escaping () throws -> [String: String], exchange: @escaping Exchange,
         endSession: @escaping (@escaping () -> Void) -> Void = { work in
             DispatchQueue.global().async(execute: DispatchWorkItem(block: work))
         }, inbound: @escaping (KJson) -> KJson?) {
        self.headers = headers
        self.exchange = exchange
        self.inbound = inbound
        self.endSession = endSession
    }

    var protocolVersion: String? {
        get { lock.withLock { version } }
        set { lock.withLock { version = newValue } }
    }
    var alive: Bool { lock.withLock { !closed } }

    private func fields(_ session: String?, _ version: String?, _ auth: [String: String], post: Bool) -> [String: String] {
        var result: [String: String] = [:]
        if post {
            result["Accept"] = "application/json, text/event-stream"
            result["Content-Type"] = "application/json; charset=utf-8"
        }
        result["Mcp-Session-Id"] = session
        result["MCP-Protocol-Version"] = version
        for (k, v) in auth {
            if let existing = result.keys.first(where: { $0.caseInsensitiveCompare(k) == .orderedSame }) {
                result.removeValue(forKey: existing)
            }
            result[k] = v
        }
        return result
    }

    private func post(_ message: KJson, _ deadline: Int64?) throws -> McpHttpReply {
        let auth = try headers()
        let snapshot = lock.withLock {
            lastHeaders = auth
            return (session, version)
        }
        let response: McpHttpReply
        do {
            response = try exchange("POST", fields(snapshot.0, snapshot.1, auth, post: true),
                                    Data(mcpJsonText(message).utf8), deadline)
        } catch let failure as McpIOFailure {
            throw failure.sessionError
        }
        try response.requireSuccess(session: snapshot.0 != nil)
        return response
    }

    func request(_ message: KJson, deadlineMs: Int64) throws -> KJson {
        let response = try post(message, deadlineMs)
        if let token = response.header("Mcp-Session-Id") { lock.withLock { session = token } }
        let handler = DispatchQueue(label: "visor.mcp.streamable.inbound")
        defer { handler.sync {} }
        var reply: KJson?
        func receive(_ text: String) {
            for item in mcpParsedMessages(text) {
                if item["method"] == nil, let id = item["id"]?.content, id == message["id"]?.content { reply = item }
                else {
                    handler.async { [self] in
                        if let answer = inbound(item) { try? send(answer) }
                    }
                }
            }
        }
        let type = response.header("Content-Type")?.components(separatedBy: ";").first?.lowercased() ?? ""
        switch type {
        case "application/json": receive(String(decoding: response.body, as: UTF8.self))
        case "text/event-stream":
            var parser = AssistantEventStream()
            func accept(_ name: String, _ data: String) -> Bool { receive(data); return reply == nil }
            if let readChunks = response.readChunks {
                do {
                    try readChunks { bytes in
                        parser.feed(bytes, onEvent: accept)
                        return reply == nil
                    }
                } catch let failure as McpIOFailure {
                    throw failure.sessionError
                }
            } else {
                parser.feed(response.body, onEvent: accept)
            }
            parser.finish(onEvent: accept)
        default:
            throw McpSessionError(kind: .notMcp, message: "the server answered with " + (type.isEmpty ? "nothing" : type) + ", not JSON")
        }
        guard let reply else { throw McpSessionError(kind: .protocolError, message: "the server ended its answer without a result") }
        return reply
    }

    func send(_ message: KJson) throws { _ = try post(message, nil) }

    func close() {
        let snapshot: (String, String?, [String: String])? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            return session.map { ($0, version, lastHeaders) }
        }
        if let (id, version, auth) = snapshot {
            let headers = fields(id, version, auth, post: false)
            endSession { [exchange] in _ = try? exchange("DELETE", headers, nil, nil) }
        }
    }
}

