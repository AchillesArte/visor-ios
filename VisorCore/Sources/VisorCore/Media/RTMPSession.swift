import Foundation

/// An opened stream. A TLS implementation verifies the certificate and hostname before use.
/// The adapter bounds reads during negotiation and may interrupt blocked I/O by closing.
public protocol RTMPStream: AnyObject {
    func readExactly(_ count: Int) throws -> [UInt8]
    func write(_ packet: Data) throws
    func close()
}

public struct RTMPSessionError: Error, CustomStringConvertible {
    public let description: String
    init(_ message: String) { description = message }
}

private enum AMF {
    case null, bool(Bool), number(Double), text(String), object([(String, AMF)]), array([AMF])

    var string: String? { if case .text(let value) = self { return value }; return nil }
    var double: Double? { if case .number(let value) = self { return value }; return nil }
    subscript(key: String) -> AMF? {
        if case .object(let pairs) = self { return pairs.last { $0.0 == key }?.1 }
        return nil
    }

    func append(to body: inout [UInt8]) {
        func key(_ s: String) -> [UInt8] { big(s.utf8.count, 2) + s.utf8 }
        switch self {
        case .null: body.append(5)
        case .bool(let b): body += [1, b ? 1 : 0]
        case .number(let n): body += [0] + big(n.isNaN ? 0x7ff8000000000000 : n.bitPattern, 8)
        case .text(let s): body += [2] + key(s)
        case .object(let pairs):
            body.append(3)
            for (k,v) in pairs { body += key(k); v.append(to: &body) }
            body += [0,0,9]
        case .array(let values):
            body += [10] + big(values.count, 4)
            for v in values { v.append(to: &body) }
        }
    }

    static func decode(_ body: [UInt8]) -> [AMF] {
        var i = 0
        let invalid = RTMPSessionError("invalid AMF")
        func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, n <= body.count - i else { throw invalid }
            defer { i += n }
            return body[i..<i+n]
        }
        func integer(_ n: Int) throws -> Int { try take(n).reduce(0) { ($0 << 8) | Int($1) } }
        func string(_ n: Int) throws -> String { try String(decoding: take(n), as: UTF8.self) }
        func read(_ depth: Int) throws -> AMF {
            guard depth <= 256 else { throw invalid }
            let type = try integer(1)
            switch type {
            case 0: return try .number(Double(bitPattern: take(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }))
            case 1: return try .bool(integer(1) != 0)
            case 2: return try .text(string(integer(2)))
            case 3,8:
                if type == 8 { _ = try take(4) }
                var pairs: [(String, AMF)] = []
                while true {
                    let key = try string(integer(2))
                    if key.isEmpty { _ = try take(1); return .object(pairs) }
                    pairs.append((key, try read(depth+1)))
                }
            case 5,6: return .null
            case 10:
                let count = try integer(4)
                guard count <= body.count-i else { throw invalid }
                return try .array((0..<count).map { _ in try read(depth+1) })
            case 12: return try .text(string(integer(4)))
            default: throw invalid
            }
        }
        var result: [AMF] = []
        while i < body.count, let v = try? read(0) { result.append(v) }
        return result
    }
}

private func big<T: FixedWidthInteger>(_ n: T, _ width: Int) -> [UInt8] {
    (0..<width).reversed().map { UInt8(truncatingIfNeeded: n >> ($0*8)) }
}

/// The session owner serialises calls on one queue. Transport cancellation is independent.
public final class RTMPSession {
    private let io: RTMPStream
    private let url: String
    private let key: String
    private var used = false
    private var closed = false
    private var inbound = 128
    private var outbound = 128
    private var received: Int64 = 0
    private var acked: Int64 = 0
    private var window: Int64 = 2_500_000
    public private(set) var streamID: Int32 = 0
    public private(set) var failure: String?

    private final class Partial {
        var type = 0, length = 0
        var extended = false
        var body: [UInt8] = []
    }
    private var channels: [Int: Partial] = [:]
    private var awaited: Double?
    private var answer: [AMF]?
    private var publishCode: String?

    public init(stream: RTMPStream, url: String, key: String) {
        self.io = stream
        var address = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        self.url = address
        self.key = key
    }

    private func read(_ n: Int) throws -> [UInt8] {
        let bytes = try io.readExactly(n)
        guard bytes.count == n else { throw RTMPSessionError("the connection closed") }
        return bytes
    }

    private func integer(_ n: Int) throws -> Int { try read(n).reduce(0) { ($0 << 8) | Int($1) } }

    private func send(_ channel: UInt8, _ type: UInt8, _ stream: Int32, _ body: [UInt8]) throws {
        let encoder = RTMPMediaEncoder(stream: stream, chunkSize: outbound)!
        try io.write(encoder.packet(channel: channel, type: type, ms: 0, body: body))
    }
    private func command(_ name: String, _ id: Double, _ args: [AMF], stream: Int32 = 0) throws {
        var body: [UInt8] = []
        for arg in [.text(name),.number(id)] + args { arg.append(to: &body) }
        try send(stream == 0 ? 3 : 5,20,stream,body)
    }
    private func call(_ name: String, _ id: Double, _ args: [AMF]) throws -> [AMF] {
        awaited = id
        answer = nil
        try command(name,id,args)
        while answer == nil { try pump() }
        awaited = nil
        return answer ?? []
    }

    public func connect(challenge: [UInt8] = (0..<1536).map { _ in UInt8.random(in: 0...255) }) throws {
        guard !used, !closed, challenge.count == 1536 else { throw RTMPSessionError("invalid handshake state") }
        used = true
        do {
            try io.write(Data([3] + Array(repeating: 0, count: 8) + challenge.dropFirst(8)))
            let version = try integer(1)
            guard version == 3 else { throw RTMPSessionError("not an RTMP server (version \(version))") }
            try io.write(Data(read(1536)))
            _ = try read(1536)
            try send(2,1,0,[0,0,16,0])
            outbound = 4096
            let app = URLComponents(string: url)?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
            guard !app.isEmpty else { throw RTMPSessionError("the server address has no application, like /live2") }
            _ = try call("connect",1,[.object([("app",.text(app)),("type",.text("nonprivate")),("flashVer",.text("FMLE/3.0 (compatible; Visor)")),("tcUrl",.text(url)),("fourCcList",.array([.text("hvc1")]))])])
            try command("releaseStream",2,[.null,.text(key)])
            try command("FCPublish",3,[.null,.text(key)])
            let reply = try call("createStream",4,[.null])
            let n = reply.count > 1 ? reply[1].double ?? 1 : 1
            streamID = n.isNaN ? 0 : Int32(min(Double(Int32.max), max(Double(Int32.min),n)))
            try command("publish",0,[.null,.text(key),.text("live")],stream: streamID)
            while publishCode == nil { try pump() }
            guard publishCode == "NetStream.Publish.Start" else { throw RTMPSessionError("the server answered \(publishCode ?? "")") }
        } catch {
            failure = failure ?? String(describing: error)
            io.close()
            closed = true
            throw error
        }
    }

    /// Reads one chunk, preserving interleaved partial messages and Kotlin's ACK accounting.
    public func pump() throws {
        guard !closed else { throw RTMPSessionError("the connection closed") }
        do { try readChunk() }
        catch {
            failure = failure ?? String(describing: error)
            throw error
        }
    }

    private func readChunk() throws {
        let header = try integer(1)
        let fmt = header >> 6
        var csid = header & 63
        if csid == 0 { csid = try 64 + integer(1) }
        else if csid == 1 {
            let ext = try read(2)
            csid = 64 + Int(ext[0]) + 256 * Int(ext[1])
        }
        let p = channels[csid] ?? Partial()
        channels[csid] = p
        if fmt <= 2 { p.extended = try integer(3) == 0xffffff }
        if fmt <= 1 { p.length = try integer(3); p.type = try integer(1) }
        if fmt == 0 { _ = try read(4) }
        if p.extended { _ = try read(4) }
        let count = min(inbound,p.length - p.body.count)
        guard count >= 0 else { throw RTMPSessionError("invalid chunk length") }
        p.body += try read(count)
        received += Int64(count + 12)
        if received - acked >= window / 2 {
            acked = received
            try send(2,3,0,big(received,4))
        }
        guard p.body.count == p.length else { return }
        let body = p.body
        p.body = []
        switch p.type {
        case 1,5:
            guard body.count >= 4 else { throw RTMPSessionError("invalid control message") }
            let value = body.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if p.type == 5 { window = Int64(Int32(bitPattern:value)) }
            else {
                inbound = Int(value & 0x7fffffff)
                guard inbound > 0 else { throw RTMPSessionError("invalid chunk size") }
            }
        case 4:
            if body.count >= 6, body[1] == 6 { try send(2,4,0,[0,7] + body[2..<6]) }
        case 20:
            let args = AMF.decode(body)
            let info = args.count >= 4 ? args[3] : nil
            switch args.first?.string {
            case "_result" where args.count >= 2 && args[1].double == awaited:
                answer = Array(args.dropFirst(2))
            case "_error":
                failure = info?["description"]?.string ?? info?["code"]?.string ?? "refused"
                if args.count >= 2, let awaited, args[1].double == awaited { throw RTMPSessionError(failure!) }
            case "onStatus":
                if let code = info?["code"]?.string, code.hasPrefix("NetStream.Publish") {
                    if code != "NetStream.Publish.Start" { failure = info?["description"]?.string ?? code }
                    publishCode = publishCode ?? code
                }
            default: break
            }
        default: break
        }
    }

    /// Builds and writes one media message on the negotiated publication stream.
    public func sendMedia(_ build: (RTMPMediaEncoder) throws -> Data) throws {
        guard !closed, failure == nil, publishCode == "NetStream.Publish.Start" else {
            throw RTMPSessionError(failure ?? "stream is not publishing")
        }
        let encoder = RTMPMediaEncoder(stream: streamID, chunkSize: outbound)!
        do { try io.write(build(encoder)) }
        catch {
            failure = String(describing: error)
            throw error
        }
    }

    public func close() {
        guard !closed else { return }
        if streamID != 0, failure == nil {
            do {
                try command("FCUnpublish",5,[.null,.text(key)])
                try command("deleteStream",0,[.null,.number(Double(streamID))])
            } catch { failure = String(describing: error) }
        }
        closed = true
        io.close()
    }
}
