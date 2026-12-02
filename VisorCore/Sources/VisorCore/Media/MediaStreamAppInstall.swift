import Foundation

/// One subscribed operation. The transport queues lease and manager replies separately.
/// Deadlines and the clock use the same monotonic millisecond timebase.
public protocol MediaAppManagerTransport: AnyObject {
    var nowMs: Int64 { get }
    func begin() async throws
    func end()
    func sendLease(type: Int, payload: [UInt8]) async throws
    func sendManager(type: Int, payload: [UInt8], freshChannel: Bool) async throws
    func receive(service: Int, until deadlineMs: Int64) async throws -> MediaAppReply?
    func wait(milliseconds: Int64) async throws
    func transfer(namespace: String, name: String, bytes: [UInt8], uuid: [UInt8], timeoutMs: Int64) async throws -> MediaAppTransfer
}

public struct MediaAppReply {
    public let type: Int
    public let payload: [UInt8]
    public init(_ type: Int, _ payload: [UInt8]) { self.type = type; self.payload = payload }
}

public enum MediaAppTransfer { case complete, failed(String), timedOut }

/// App manager lifecycle. Device I/O, transfer and timers belong to the transport.
public struct MediaAppInstall {
    private let link: MediaAppManagerTransport
    private let requestId: () -> String
    private let fileId: () -> [UInt8]
    public init(transport: MediaAppManagerTransport,
                requestId: @escaping () -> String = { UUID().uuidString.lowercased() },
                fileId: @escaping () -> [UInt8] = { (0..<16).map { _ in UInt8.random(in: .min ... .max) } }) {
        self.link = transport
        self.requestId = requestId
        self.fileId = fileId
    }

    private func next(_ timeout: Int64) async throws -> MediaAppReply? {
        try await link.receive(service: 66, until: link.nowMs &+ timeout)
    }
    private func withManager(megabytes: Int64, note: (String) -> Void,
                             work: () async throws -> String) async throws -> String {
        let lease = try Wire.fieldVarintNonZero(1, 18)
        try await link.begin()
        defer { link.end() }
        let answer: String
        do {
            try await link.sendLease(type: 1, payload: lease)
            answer = try await start(megabytes: megabytes, note: note, work: work)
        } catch {
            try? await link.sendLease(type: 2, payload: lease)
            throw error
        }
        try await link.sendLease(type: 2, payload: lease)
        return answer
    }
    private func start(megabytes: Int64, note: (String) -> Void,
                       work: () async throws -> String) async throws -> String {
        let deadline = link.nowMs &+ 15_000
        while true {
            guard let reply = try await link.receive(service: 56, until: deadline) else {
                return "the app manager was not bound (no answer)"
            }
            let state = try Wire.parse(reply.payload).varint(2)
            note("App install: lease answer type \(reply.type), state \(state)")
            if reply.type == 4 { return "the app manager was not bound (lease refused)" }
            if reply.type == 3 && state == 1 { break }
        }
        let start = try SnApp.app(14, policy: Wire.fieldBytes(1, Wire.fieldVarintNonZero(1, megabytes)))
        for attempt in 1...4 {
            try await link.wait(milliseconds: 1_500)
            try await link.sendManager(type: SnApp.MT_START_APP, payload: start, freshChannel: true)
            if let reply = try await next(4_000) {
                note("App install: \(try describe(reply))")
                return try await work()
            }
            note("App install: no answer to the start yet (try \(attempt))")
        }
        return "the app manager's service never answered"
    }

    public func install(bytes: [UInt8], packageName: String, versionCode: Int64,
                        note: (String) -> Void = { _ in }) async throws -> String {
        let length = Int64(bytes.count)
        return try await withManager(megabytes: length / 1_048_576 + 50, note: note) {
            let uuid = fileId()
            guard uuid.count == 16 else { throw ProtocolError.invalidArgument("file ID must contain 16 bytes") }
            let key = try Wire.fieldString(1, requestId())
            let request = try Wire.fieldBytes(1, key) + Wire.fieldString(2, packageName)
                + Wire.fieldString(3, String(versionCode)) + Wire.fieldBytes(4, uuid)
                + Wire.fieldVarintNonZero(5, length) + Wire.fieldString(8, packageName)
            try await link.sendManager(type: 2500, payload: request, freshChannel: false)
            note("App install: asked to install \(packageName) (\(airshipSizeWords(length)))")
            guard let reply = try await next(15_000) else { return "no answer to the install request" }
            let description = try describe(reply)
            note("App install: \(description)")
            let f = try Wire.parse(reply.payload)
            guard reply.type == 2501, f.varint(2) == 0, f.varint(4) == 0 else { return description }
            switch try await link.transfer(namespace: "appmanager", name: packageName + ".apk", bytes: bytes, uuid: uuid, timeoutMs: 600_000) {
            case .timedOut: return "transfer failed: no link or no answer"
            case .failed(let reason): return "transfer failed: \(reason)"
            case .complete: note("App install: file sent")
            }
            while let reply = try await next(120_000) {
                let description = try describe(reply)
                note("App install: \(description)")
                if reply.type == 2503 { return description }
                if reply.type == 2502, try Wire.parse(reply.payload).varint(3) == 3 { return "installed" }
            }
            return "no word from the glasses after the transfer"
        }
    }
    public func query(packageName: String, note: (String) -> Void = { _ in }) async throws -> String {
        try await withManager(megabytes: 50, note: note) {
            let key = try Wire.fieldString(1, requestId())
            let request = try Wire.fieldBytes(1,key) + Wire.fieldString(2,packageName)
            try await link.sendManager(type: 2800, payload: request, freshChannel: false)
            guard let reply = try await next(15_000) else { return "no answer" }
            guard reply.type == 2801 else { return try describe(reply) }
            let f = try Wire.parse(reply.payload)
            let version = String(decoding: f.bytes(4), as: UTF8.self)
            return "installed=\(f.varint(5) != 0) versionCode=\(f.varint(3)) versionName=\(version) sideloaded=\(f.varint(8) != 0) system=\(f.varint(7) != 0) entitled=\(f.varint(6) != 0)"
        }
    }
    private func describe(_ reply: MediaAppReply) throws -> String {
        let f = try Wire.parse(reply.payload)
        let text = String(decoding: f.bytes(5), as: UTF8.self)
        switch reply.type {
        case SnApp.MT_START_APP_RESPONSE: return "app manager start: \(SnApp.words(f.varint(1))), status \(f.varint(2))"
        case 2501: return kotlinTrim("answer: file action \(f.varint(2)), error \(f.varint(4)) \(text)")
        case 2502:
            let stages = ["unknown","transfer","installing","complete","stopped"]
            let index = Int(Int32(truncatingIfNeeded: f.varint(3)))
            return "stage " + (stages.indices.contains(index) ? stages[index] : String(f.varint(3)))
        case 2503: return "\(SnApp.words(f.varint(4))) at stage \(f.varint(3)): \(text)"
        default: return "message \(reply.type), \(reply.payload.count) bytes"
        }
    }
}
