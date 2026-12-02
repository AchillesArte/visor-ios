import Foundation

enum McpLinkKind: String { case auto = "AUTO", streamable = "STREAMABLE", sse = "SSE" }

struct McpSessionError: Error {
    enum Kind { case sessionGone, unauthorized, unreachable, notMcp, localNetwork, protocolError, rpcError, timeout, forbidden }
    let kind: Kind
    let message: String
    var challenge: String? = nil
}

/// The transport applies the supplied deadline. Only an expired request deadline throws McpDeadline.
struct McpDeadline: Error {}
protocol McpSessionLink: AnyObject {
    var kind: McpLinkKind { get }
    var alive: Bool { get }
    var protocolVersion: String? { get set }
    func request(_ message: KJson, deadlineMs: Int64) throws -> KJson
    func send(_ message: KJson) throws
    func close()
}

struct McpToolDescription {
    let name, title, description: String
    let schema: KJson
    let readOnly: Bool
}
struct McpPeerInfo {
    struct Icon { let src, mimeType, sizes, theme: String }
    let name, version, protocolVersion, instructions, website: String
    let transport: McpLinkKind
    let icons: [Icon]
}

private func obj(_ pairs: [(String,KJson)] = []) -> KJson { .object(KMap(pairs)) }
/// Compact framing used by the JVM parity reference (android-json.jar, backed by java.util.HashMap).
func mcpJsonText(_ value: KJson) -> String {
    func quote(_ text: String) -> String { kotlinxQuoted(text).replacingOccurrences(of: "/", with: "\\/") }
    switch value {
    case .null: return "null"
    case .string(let s): return quote(s)
    case .array(let items): return "[" + items.map(mcpJsonText).joined(separator: ",") + "]"
    case .object(let map):
        var ordered = JHashMap<KJson>()
        for (key,value) in map.entries { ordered[key] = value }
        return "{" + ordered.ordered.map { quote($0.key) + ":" + mcpJsonText($0.value) }.joined(separator: ",") + "}"
    case .literal(let s):
        if let i = Int64(s) { return String(i) }
        guard let d = Double(s), d.isFinite else { return s }
        if d == 0, d.sign == .minus { return "-0" }
        let integer = javaD2L(d)
        return Double(integer) == d ? String(integer) : javaDoubleToString(d)
    }
}
private func str(_ json: KJson?, _ key: String) -> String {
    guard let value = json?[key], value != .null else { return "" }
    return value.content ?? mcpJsonText(value)
}
private func bool(_ json: KJson?, _ key: String) -> Bool {
    json?[key]?.content?.lowercased() == "true"
}
private func fallback(_ text: String, _ other: @autoclosure () -> String) -> String { text.isEmpty ? other() : text }

/// One MCP session. A factory opens an already-connected link and installs the inbound handler.
final class McpConnection {
    typealias Factory = (McpLinkKind, @escaping (KJson) -> KJson?) throws -> McpSessionLink
    static let latest = "2025-11-25"
    private let path: String
    private let hint: McpLinkKind
    private let version: String
    private let make: Factory
    private let recover: (String?) throws -> Bool
    private let notice: (KJson) -> Void
    private let schedule: (@escaping () -> Void) -> Void
    private let now: () -> Int64
    private let state = NSLock()
    private let opening = NSLock()
    private var closed = false
    private var transport: McpSessionLink?
    private var nextID: Int64 = 0
    private var peer: McpPeerInfo?
    private var usedAt: Int64
    var info: McpPeerInfo? { state.withLock { peer } }
    var lastUsed: Int64 { state.withLock { usedAt } }

    init(path: String, hint: McpLinkKind = .auto, version: String,
         make: @escaping Factory, recover: @escaping (String?) throws -> Bool = { _ in false },
         notice: @escaping (KJson) -> Void = { _ in },
         schedule: @escaping (@escaping () -> Void) -> Void = { job in DispatchQueue.global().async(execute: DispatchWorkItem(block: job)) },
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.path = path
        self.hint = hint
        self.version = version
        self.make = make
        self.recover = recover
        self.notice = notice
        self.schedule = schedule
        self.now = now
        usedAt = now()
    }

    static func frame(_ method: String, _ params: KJson? = nil, _ id: Int64? = nil) -> KJson {
        var fields = KMap<KJson>([("jsonrpc", .string("2.0"))])
        if let id { fields["id"] = .literal(String(id)) }
        fields["method"] = .string(method)
        if let params { fields["params"] = params }
        return .object(fields)
    }
    func inbound(_ message: KJson) -> KJson? {
        guard let id = message["id"] else { notice(message); return nil }
        let method = str(message, "method")
        var fields = KMap<KJson>([("jsonrpc", .string("2.0")), ("id", id)])
        if method == "ping" {
            fields["result"] = obj()
        } else {
            fields["error"] = obj([("code", .literal("-32601")), ("message", .string("Visor does not offer " + method))])
        }
        return .object(fields)
    }
    func close() {
        let previous = state.withLock {
            closed = true
            defer { transport = nil }
            return transport
        }
        previous?.close()
    }
    private func exchange(_ t: McpSessionLink, _ method: String, _ params: KJson?, _ timeout: Int64) throws -> KJson {
        let id = state.withLock { nextID &+= 1; return nextID }
        let response: KJson
        do {
            response = try t.request(Self.frame(method, params, id), deadlineMs: timeout)
        } catch is McpDeadline {
            let detail = obj([("requestId", .literal(String(id))), ("reason", .string("timed out"))])
            schedule { try? t.send(Self.frame("notifications/cancelled", detail)) }
            throw McpSessionError(kind: .timeout, message: "no answer to \(method) in \(timeout / 1000) s")
        }
        if let error = response["error"], error.object != nil {
            let code = Double(str(error, "code")).map(javaD2I) ?? 0
            throw McpSessionError(kind: .rpcError, message: fallback(str(error, "message"), "error \(code)"))
        }
        return .object(response["result"]?.object ?? KMap())
    }
    private func initialize(_ t: McpSessionLink) throws {
        let client = obj([("name", .string("visor")), ("title", .string("Visor")), ("version", .string(version))])
        let params = obj([("protocolVersion", .string(Self.latest)), ("capabilities", obj()), ("clientInfo", client)])
        let result = try exchange(t, "initialize", params, 12_000)
        let negotiated = fallback(str(result, "protocolVersion"), Self.latest)
        t.protocolVersion = negotiated
        try t.send(Self.frame("notifications/initialized"))
        let server = result["serverInfo"]
        let icons = (server?["icons"]?.array ?? []).compactMap { item -> McpPeerInfo.Icon? in
            let src = str(item, "src")
            guard !src.isEmpty else { return nil }
            return .init(src: src, mimeType: str(item, "mimeType"), sizes: str(item, "sizes"), theme: str(item, "theme"))
        }
        let value = McpPeerInfo(name: fallback(str(server, "title"), str(server, "name")), version: str(server,"version"),
                                protocolVersion: negotiated, instructions: str(result,"instructions"), website: str(server,"websiteUrl"),
                                transport: t.kind, icons: icons)
        state.withLock { peer = value }
    }
    private func connected() throws -> (McpSessionLink, Bool) {
        try opening.withLock {
            if let t = state.withLock({ transport }), t.alive { return (t, false) }
            let sseFirst = hint == .sse || (hint == .auto && path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression).hasSuffix("/sse"))
            let kinds: [McpLinkKind] = sseFirst ? [.sse, .streamable] : [.streamable, .sse]
            var first = ""
            for kind in kinds {
                var opened: McpSessionLink?
                do {
                    let t = try make(kind, { [weak self] in self?.inbound($0) })
                    opened = t
                    try initialize(t)
                    try state.withLock {
                        guard !closed else { throw McpSessionError(kind: .unreachable, message: "closed") }
                        transport = t
                    }
                    return (t, true)
                } catch {
                    opened?.close()
                    guard let e = error as? McpSessionError, e.kind == .notMcp else { throw error }
                    if first.isEmpty { first = e.message }
                }
            }
            throw McpSessionError(kind: .notMcp, message: "this address does not answer as an MCP server (\(first))")
        }
    }
    func request(_ method: String, params: KJson? = nil, timeoutMs: Int64) throws -> KJson {
        let timestamp = now()
        state.withLock { usedAt = timestamp }
        var retried = false
        while true {
            var used: McpSessionLink?
            var fresh = true
            do {
                let (t, isNew) = try connected()
                used = t
                fresh = isNew
                return try exchange(t, method, params, timeoutMs)
            } catch let e as McpSessionError {
                if let used, [.sessionGone,.unauthorized,.unreachable,.notMcp,.localNetwork,.protocolError].contains(e.kind) {
                    state.withLock { if transport === used { transport = nil } }
                    used.close()
                }
                guard !retried else { throw e }
                switch e.kind {
                case .sessionGone: break
                case .unauthorized: guard try recover(e.challenge) else { throw e }
                case .unreachable: guard used != nil, !fresh else { throw e }
                default: throw e
                }
                retried = true
            }
        }
    }
    func tools() throws -> [McpToolDescription] {
        var tools: [McpToolDescription] = []
        var cursor: String?
        for _ in 0..<20 {
            let page = try request("tools/list", params: cursor.map { obj([("cursor", .string($0))]) }, timeoutMs: 15_000)
            for item in page["tools"]?.array ?? [] {
                let name = str(item, "name")
                if name.isEmpty { continue }
                let annotations = item["annotations"]
                var schema = item["inputSchema"]?.object ?? KMap([("type", .string("object"))])
                if schema["properties"] == nil { schema["properties"] = obj() }
                tools.append(.init(name: name, title: fallback(str(item,"title"), str(annotations,"title")), description: str(item,"description"),
                                   schema: .object(schema), readOnly: bool(annotations,"readOnlyHint")))
            }
            let next = str(page, "nextCursor")
            if next.isEmpty { break }
            cursor = next
        }
        return tools
    }
    func call(_ name: String, arguments: KJson, timeoutMs: Int64) throws -> (text: String, isError: Bool) {
        do {
            let params = obj([("name", .string(name)), ("arguments", arguments)])
            let result = try request("tools/call", params: params, timeoutMs: timeoutMs)
            return (Self.render(result), bool(result,"isError"))
        } catch let e as McpSessionError where e.kind == .rpcError {
            return ("Error: " + e.message, true)
        }
    }
    static func render(_ result: KJson) -> String {
        var parts: [String] = []
        for item in result["content"]?.array ?? [] {
            let type = str(item,"type")
            switch type {
            case "text": parts.append(str(item,"text"))
            case "image", "audio": parts.append("[\(type), \(str(item,"mimeType"))]")
            case "resource":
                if let r = item["resource"], r.object != nil { parts.append(fallback(str(r,"text"), "[resource \(str(r,"uri"))]")) }
            case "resource_link": parts.append(kotlinTrim(str(item,"name") + " " + str(item,"uri")))
            default: break
            }
        }
        if parts.isEmpty, let content = result["structuredContent"], content.object != nil { parts.append(mcpJsonText(content)) }
        let text = fallback(parts.joined(separator: "\n"), "Done.")
        let count = text.utf16.count
        guard count > 16_000 else { return text }
        return String(decoding: text.utf16.prefix(16_000), as: UTF16.self) + "\n[cut: \(count - 16_000) more characters]"
    }
}
